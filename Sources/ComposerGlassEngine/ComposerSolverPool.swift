import Foundation

struct ComposerSolverLink: Equatable, Sendable {
  struct Key: Hashable, Sendable {
    let name: String
    let constraint: String
  }

  let requirement: ComposerResolutionRequirement
  let constraint: ComposerConstraint

  var name: String { requirement.package }
  var key: Key { Key(name: name, constraint: requirement.constraint) }

  init(_ requirement: ComposerResolutionRequirement) throws {
    guard ComposerPackageName.isValid(requirement.package),
      requirement.package == requirement.package.lowercased()
    else { throw ComposerDependencyResolverError.invalidPackageName(requirement.package) }
    guard let constraint = try? ComposerConstraint.parse(requirement.constraint) else {
      throw ComposerDependencyResolverError.invalidConstraint(requirement)
    }
    self.requirement = requirement
    self.constraint = constraint
  }
}

/// Discovers candidates from the configured sources and translates Composer
/// package rules to a SAT problem. Repository and policy work stays outside the solver.
struct ComposerSolverPool {
  struct Candidate: Sendable {
    let package: ComposerRepositoryPackage
    let original: ComposerVersion
    let version: ComposerVersion
    let alias: ComposerResolvedAlias?
    let requires: [ComposerSolverLink]
    let conflicts: [ComposerSolverLink]
    let provided: [String: [ComposerConstraint]]
    let replaces: Set<String>
    let invalidReason: ComposerResolutionProblem?

    func matches(_ link: ComposerSolverLink) -> Bool {
      if link.name == package.name {
        return link.constraint.matches(original) || link.constraint.matches(version)
      }
      return provided[link.name]?.contains { $0.overlaps(link.constraint) } == true
    }
  }

  private let source: any ComposerPackageSource
  private let platform: ComposerResolutionPlatform
  private let roots: [ComposerSolverLink]
  private let fixedLinks: [String: ComposerConstraint]
  private let occupiedNames: Set<String>
  private let minimumStability: ComposerStability
  private let preferStable: Bool
  private let aliases: [String: ComposerResolvedAlias]
  private let rootConflicts: [ComposerSolverLink]
  private let rootByName: [String: ComposerSolverLink]
  private let stabilityFlags: [String: ComposerStability]

  private(set) var candidates: [Candidate] = []
  private var indexed: [String: [Int]] = [:]
  private var identities: [String: Set<ComposerVersion>] = [:]
  private var loaded: [String: [Candidate]] = [:]
  private var availableVersions: [String: [String]] = [:]
  private var requestedKeys = Set<ComposerSolverLink.Key>()
  private var requests: [ComposerSolverLink] = []

  init(
    source: any ComposerPackageSource, platform: ComposerResolutionPlatform, roots: [ComposerSolverLink],
    fixedLinks: [String: ComposerConstraint], occupiedNames: Set<String>,
    minimumStability: ComposerStability, preferStable: Bool,
    aliases: [String: ComposerResolvedAlias], rootConflicts: [ComposerSolverLink]
  ) {
    self.source = source
    self.platform = platform
    self.roots = roots
    self.fixedLinks = fixedLinks
    self.occupiedNames = occupiedNames
    self.minimumStability = minimumStability
    self.preferStable = preferStable
    self.aliases = aliases
    self.rootConflicts = rootConflicts
    self.rootByName = Dictionary(roots.map { ($0.name, $0) }, uniquingKeysWith: { first, _ in first })
    self.stabilityFlags = Dictionary(roots.compactMap { link -> (String, ComposerStability)? in
      let text = link.requirement.constraint
      guard let flag = ComposerDependencyResolver.stabilityFlag(in: text) else { return nil }
      return (link.name, text.contains("@") ? flag : min(flag, minimumStability))
    }, uniquingKeysWith: min)
  }

  mutating func load() async throws {
    enqueue(roots)
    var cursor = 0
    var triedProviders = Set<String>()
    while true {
      while cursor < requests.count {
        try Task.checkCancellation()
        let boundary = requests.count
        let batch = Array(requests[cursor..<boundary])
        cursor = boundary
        try await fetchNames(batch.map(\.name))
        for link in batch {
          let narrowed = rootByName[link.name] ?? link
          for candidate in loaded[link.name] ?? [] where candidate.matches(narrowed) {
            register(candidate)
          }
        }
      }

      guard let virtualSource = source as? any ComposerVirtualPackageSource,
        virtualSource.discoversVirtualCandidates
      else { return }
      let missing = requests.filter { link in
        (availableVersions[link.name] ?? []).isEmpty
          && (indexed[link.name] ?? []).allSatisfy { !candidates[$0 - 1].matches(link) }
      }
      var fetched = false
      for link in missing where triedProviders.insert(link.name).inserted {
        try Task.checkCancellation()
        fetched = true
        let variants = try await virtualSource.providerPackages(
          for: link.name, includeDevelopmentVersions: stabilityForName(link.name) == .development
        )
        let related = missing.filter { $0.name == link.name }
        for package in variants {
          if let candidate = makeCandidate(package), related.contains(where: candidate.matches) {
            register(candidate)
          }
        }
      }
      if !fetched || cursor == requests.count { return }
    }
  }

  private mutating func enqueue(_ links: [ComposerSolverLink]) {
    for link in links where !isFixed(link)
      && !ComposerPlatformPackage.isPlatformName(link.name)
      && !occupiedNames.contains(link.name)
      && requestedKeys.insert(link.key).inserted
    {
      requests.append(link)
    }
  }

  private func stabilityForName(_ name: String) -> ComposerStability {
    stabilityFlags[name] ?? minimumStability
  }

  private mutating func fetchNames(_ names: [String]) async throws {
    var seen = Set<String>()
    let missing = names.filter { loaded[$0] == nil && seen.insert($0).inserted }
    let source = self.source
    for start in stride(from: 0, to: missing.count, by: 12) {
      let requests = missing[start..<min(start + 12, missing.count)].map {
        ($0, stabilityForName($0) == .development)
      }
      let results = try await withThrowingTaskGroup(
        of: (String, [ComposerRepositoryPackage]).self
      ) { group in
        for (name, development) in requests {
          group.addTask {
            (name, try await source.packages(named: name, includeDevelopmentVersions: development))
          }
        }
        var responses: [String: [ComposerRepositoryPackage]] = [:]
        for try await (name, packages) in group { responses[name] = packages }
        return responses
      }
      for (name, _) in requests {
        let packages = results[name] ?? []
        availableVersions[name] = Array(Set(packages.map(\.version))).sorted()
        loaded[name] = packages.compactMap(makeCandidate)
      }
    }
  }

  private mutating func register(_ candidate: Candidate) {
    let name = candidate.package.name
    guard identities[name, default: []].insert(candidate.original).inserted else { return }
    candidates.append(candidate)
    let id = candidates.count
    indexed[name, default: []].append(id)
    for provided in candidate.provided.keys where provided != name {
      indexed[provided, default: []].append(id)
    }
    if candidate.invalidReason == nil && candidate.package.blockedByPolicy == nil {
      enqueue(candidate.requires)
    }
  }

  private func makeCandidate(_ package: ComposerRepositoryPackage) -> Candidate? {
    let rawVersion = package.normalizedVersion ?? package.version
    guard let original = (try? ComposerVersion(rawVersion)) ?? ComposerDependencyResolver.parseBranchAlias(rawVersion)
    else { return nil }
    let alias: ComposerResolvedAlias?
    let version: ComposerVersion
    if let configured = aliases[package.name],
      (try? ComposerVersion(configured.version)) == original,
      let parsed = try? ComposerVersion(configured.normalizedAlias)
    {
      alias = configured
      version = parsed
    } else if original.branchName != nil, let branchAlias = package.branchAlias,
      let parsed = ComposerDependencyResolver.parseBranchAlias(branchAlias)
    {
      alias = .init(
        package: package.name, version: package.version, alias: branchAlias,
        normalizedAlias: parsed.normalized, declaredByRoot: false
      )
      version = parsed
    } else {
      alias = nil
      version = original
    }

    do {
      let replacements = try package.replaces()
      let provisions = try package.provides()
      let exposedNames = [package.name] + replacements.keys + provisions.keys
      let threshold = exposedNames.compactMap { stabilityFlags[$0] }.min()
        ?? minimumStability
      guard original.stability >= threshold else { return nil }
      if let root = rootByName[package.name],
        !root.constraint.matches(original), !root.constraint.matches(version)
      {
        return nil
      }
      func links(_ map: [String: String], field: String) throws -> [ComposerSolverLink] {
        let preferred = package.jsonKeyOrders["/" + field] ?? []
        let keys = preferred + map.keys.filter { !preferred.contains($0) }.sorted()
        return try keys.compactMap { name in
          guard name != package.name, let text = map[name] else { return nil }
          return try ComposerSolverLink(.init(
            package: name, constraint: text == "self.version" ? original.normalized : text, requiredBy: package.name
          ))
        }
      }

      var provided: [String: [ComposerConstraint]] = [:]
      for map in [provisions, replacements] {
        for (name, constraint) in map {
          if constraint == "self.version" {
            provided[name, default: []].append(try ComposerConstraint.parse(original.normalized))
            if version != original {
              provided[name, default: []].append(try ComposerConstraint.parse(version.normalized))
            }
          } else {
            provided[name, default: []].append(try ComposerConstraint.parse(constraint))
          }
        }
      }
      return Candidate(
        package: package, original: original, version: version, alias: alias,
        requires: try links(package.requirements(), field: "require"),
        conflicts: try links(package.conflicts(), field: "conflict"),
        provided: provided, replaces: Set(replacements.keys), invalidReason: nil
      )
    } catch {
      let requirement: ComposerResolutionRequirement?
      if case ComposerDependencyResolverError.invalidConstraint(let link) = error { requirement = link }
      else { requirement = nil }
      let problem = ComposerResolutionProblem(
        package: requirement?.package ?? package.name,
        reason: .invalidConstraint(requirement?.constraint ?? "require/conflict/provide/replace"),
        requirements: requirement.map { [$0] } ?? [],
        availableVersions: [package.version]
      )
      return Candidate(
        package: package, original: original, version: version, alias: alias,
        requires: [], conflicts: [], provided: [:], replaces: [], invalidReason: problem
      )
    }
  }

  private func isFixed(_ link: ComposerSolverLink) -> Bool {
    fixedLinks[link.name]?.overlaps(link.constraint) == true
      || platform.version(for: link.name).map(link.constraint.matches) == true
  }

  func solve(
    _ requirements: [ComposerSolverLink], allowed: Set<Int>? = nil,
    progress: (@Sendable (ComposerResolutionEvent) async -> Void)? = nil
  ) async throws -> Set<Int> {
    let universe = allowed ?? Set(candidates.indices.map { $0 + 1 })
    var matches: [ComposerSolverLink.Key: [Int]] = [:]
    func providers(_ link: ComposerSolverLink) -> [Int] {
      if let cached = matches[link.key] { return cached }
      let result = (indexed[link.name] ?? []).filter {
        universe.contains($0) && candidates[$0 - 1].matches(link)
      }
      matches[link.key] = result
      return result
    }

    var clauses: [ComposerSATClause] = []
    var choices: [ComposerSATChoice] = []
    var groups: [String: [Int]] = [:]
    var visited = Set<Int>()
    var seeds: [Int] = []

    for link in requirements where !isFixed(link) {
      let ids = providers(link)
      clauses.append(.init(ids, problem: dependencyProblem(link)))
      choices.append(.init(issuer: nil, name: link.name, candidates: ids))
      seeds.append(contentsOf: ids.sorted())
    }

    var dependencyChoices: [ComposerSATChoice] = []
    var discovered: [Int] = []
    // Composer walks each root candidate's reachable requirements before
    // building rules for the next root candidate.
    for seed in seeds where visited.insert(seed).inserted {
      var queue = [seed]
      var cursor = 0
      while cursor < queue.count {
        try Task.checkCancellation()
        let id = queue[cursor]
        cursor += 1
        discovered.append(id)
        let candidate = candidates[id - 1]
        if let invalid = candidate.invalidReason {
          clauses.append(.init([-id], problem: invalid))
          continue
        }
        if let policy = candidate.package.blockedByPolicy {
          clauses.append(.init([-id], problem: .init(
            package: candidate.package.name, reason: .blockedByPolicy(policy),
            requirements: requirements.filter { $0.name == candidate.package.name }.map(\.requirement),
            availableVersions: [candidate.package.version]
          )))
          continue
        }
        for name in candidate.replaces.union([candidate.package.name]).sorted() {
          if occupiedNames.contains(name) || platform.version(for: name) != nil {
            let conflict = ComposerResolutionRequirement(package: name, constraint: "*")
            clauses.append(.init([-id], problem: conflictProblem(conflict, candidate: candidate)))
          }
          groups[name, default: []].append(id)
        }
        for link in candidate.requires where !isFixed(link) {
          let ids = providers(link)
          if ids.contains(id) { continue }
          clauses.append(.init([-id] + ids, problem: dependencyProblem(link)))
          dependencyChoices.append(.init(issuer: id, name: link.name, candidates: ids))
          queue.append(contentsOf: ids.sorted().filter { visited.insert($0).inserted })
        }
      }
    }
    choices += dependencyChoices

    for conflict in rootConflicts {
      if platform.version(for: conflict.name).map(conflict.constraint.matches) == true {
        clauses.append(.init([], problem: .init(
          package: conflict.name,
          reason: .packageConflict(conflictingPackage: conflict.name, constraint: conflict.requirement.constraint),
          requirements: [conflict.requirement]
        )))
      }
      if groups[conflict.name] == nil { continue }
      for id in providers(conflict) where visited.contains(id) {
        clauses.append(.init([-id], problem: conflictProblem(conflict.requirement, candidate: candidates[id - 1])))
      }
    }
    for id in discovered {
      for conflict in candidates[id - 1].conflicts {
        if isFixed(conflict) {
          clauses.append(.init([-id], problem: conflictProblem(conflict.requirement, candidate: candidates[id - 1])))
        }
        if groups[conflict.name] == nil { continue }
        for other in providers(conflict) where other != id && visited.contains(other) {
          clauses.append(.init([-id, -other], problem: conflictProblem(conflict.requirement, candidate: candidates[id - 1])))
        }
      }
    }

    let mutexes = groups.sorted { $0.key < $1.key }.map(\.value).filter { $0.count > 1 }
    var solver = ComposerSATSolver(variableCount: candidates.count, clauses: clauses, mutexes: mutexes)
    let eventCandidates = candidates
    let callback: (@Sendable (ComposerSATEvent) async -> Void)?
    if let progress {
      callback = { event in
        switch event {
        case .selected(let name, let count, let id):
          await progress(.evaluatingPackage(name: name, candidateCount: count))
          await progress(.tryingVersion(package: name, version: eventCandidates[id - 1].package.version))
        case .reverted(let name, let id):
          await progress(.backtracking(package: name, version: eventCandidates[id - 1].package.version))
        }
      }
    } else {
      callback = nil
    }
    switch try await solver.solve(
      choices: choices, prefer: { name, ids in preferred(ids, for: name) }, progress: callback
    ) {
    case .solution(let selected):
      return selected
    case .conflict(let problem):
      if let problem { throw ComposerDependencyResolverError.resolutionFailed(problem) }
      guard let fallback = requirements.first else { return [] }
      throw ComposerDependencyResolverError.resolutionFailed(dependencyProblem(fallback))
    }
  }

  private func preferred(_ ids: [Int], for name: String) -> [Int] {
    let vendor = name.split(separator: "/").first
    var versions: [String: Int] = [:]
    for id in ids {
      let candidate = candidates[id - 1]
      let package = candidate.package.name
      if let existing = versions[package] {
        let other = candidates[existing - 1]
        if preferStable && candidate.original.stability != other.original.stability {
          if candidate.original.stability > other.original.stability { versions[package] = id }
        } else if candidate.version > other.version || (candidate.version == other.version && id < existing) {
          versions[package] = id
        }
      } else {
        versions[package] = id
      }
    }
    return versions.values.sorted { leftID, rightID in
      let left = candidates[leftID - 1]
      let right = candidates[rightID - 1]
      let leftReplaces = left.replaces.contains(right.package.name)
      let rightReplaces = right.replaces.contains(left.package.name)
      if leftReplaces != rightReplaces { return rightReplaces }
      let leftVendor = left.package.name.split(separator: "/").first == vendor
      let rightVendor = right.package.name.split(separator: "/").first == vendor
      if leftVendor != rightVendor { return leftVendor }
      return leftID < rightID
    }
  }

  private func dependencyProblem(_ link: ComposerSolverLink) -> ComposerResolutionProblem {
    let versions: [String]
    let reason: ComposerResolutionProblemReason
    if let version = platform.version(for: link.name) {
      reason = .platformVersionMismatch(actualVersion: version.original)
      versions = [version.original]
    } else if ComposerPlatformPackage.isPlatformName(link.name) {
      reason = .platformPackageUnavailable
      versions = []
    } else {
      versions = availableVersions[link.name] ?? []
      reason = versions.isEmpty && indexed[link.name] == nil ? .packageNotFound : .noCompatibleVersion
    }
    return .init(package: link.name, reason: reason, requirements: [link.requirement], availableVersions: versions)
  }

  private func conflictProblem(
    _ requirement: ComposerResolutionRequirement, candidate: Candidate
  ) -> ComposerResolutionProblem {
    .init(
      package: candidate.package.name,
      reason: .packageConflict(conflictingPackage: requirement.package, constraint: requirement.constraint),
      requirements: [requirement], availableVersions: [candidate.package.version]
    )
  }
}
