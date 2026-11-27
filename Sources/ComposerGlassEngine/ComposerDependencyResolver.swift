import Foundation

/// A source of Composer package versions. Repository clients and deterministic
/// in-memory sources can both participate in dependency resolution.
public protocol ComposerPackageSource: Sendable {
  func packages(
    named packageName: String,
    includeDevelopmentVersions: Bool
  ) async throws -> [ComposerRepositoryPackage]
}

public protocol ComposerVirtualPackageSource: ComposerPackageSource {
  var discoversVirtualCandidates: Bool { get }

  func providerPackages(
    for virtualPackageName: String,
    includeDevelopmentVersions: Bool
  ) async throws -> [ComposerRepositoryPackage]
}

extension ComposerVirtualPackageSource {
  public var discoversVirtualCandidates: Bool { true }
}

extension ComposerRepositoryClient: ComposerVirtualPackageSource {
  // An index of possible Packagist providers is diagnostic information.
  // Composer only solves with providers brought into the pool by package links.
  public nonisolated var discoversVirtualCandidates: Bool { false }
}

public enum ComposerResolutionPlatformError: Error, Equatable, Sendable {
  case invalidPackageName(String)
  case invalidVersion(package: String, version: String)
}

/// The immutable virtual packages used while resolving PHP and extension
/// requirements. These packages are checked but never included in the result.
public struct ComposerResolutionPlatform: Equatable, Sendable {
  public static let empty = ComposerResolutionPlatform(validatedPackages: [:])

  public private(set) var packages: [String: ComposerVersion]

  public init(packages: [String: String] = [:]) throws {
    var parsed: [String: ComposerVersion] = [:]
    for (name, value) in packages {
      guard ComposerPlatformPackage.isPlatformName(name), name == name.lowercased() else {
        throw ComposerResolutionPlatformError.invalidPackageName(name)
      }
      do {
        parsed[name] = try ComposerVersion(value)
      } catch {
        throw ComposerResolutionPlatformError.invalidVersion(package: name, version: value)
      }
    }
    self.packages = parsed
  }

  private init(validatedPackages: [String: ComposerVersion]) {
    self.packages = validatedPackages
  }

  public func version(for packageName: String) -> ComposerVersion? {
    packages[packageName]
  }
}

/// One constraint contributing to a resolution decision or failure.
public struct ComposerResolutionRequirement: Equatable, Sendable {
  public let package: String
  public let constraint: String
  public let requiredBy: String?

  public init(package: String, constraint: String, requiredBy: String? = nil) {
    self.package = package
    self.constraint = constraint
    self.requiredBy = requiredBy
  }
}

public enum ComposerResolutionProblemReason: Equatable, Sendable {
  case packageNotFound
  case noCompatibleVersion
  case blockedByPolicy(String)
  case invalidConstraint(String)
  case platformPackageUnavailable
  case platformVersionMismatch(actualVersion: String)
  case packageConflict(conflictingPackage: String, constraint: String)
}

/// A stable, UI-independent explanation of why a resolution branch failed.
public struct ComposerResolutionProblem: Equatable, Sendable {
  public let package: String
  public let reason: ComposerResolutionProblemReason
  public let requirements: [ComposerResolutionRequirement]
  public let availableVersions: [String]

  public init(
    package: String,
    reason: ComposerResolutionProblemReason,
    requirements: [ComposerResolutionRequirement],
    availableVersions: [String] = []
  ) {
    self.package = package
    self.reason = reason
    self.requirements = requirements
    self.availableVersions = availableVersions
  }
}

public enum ComposerDependencyResolverError: Error, Equatable, Sendable {
  case invalidPackageName(String)
  case invalidConstraint(ComposerResolutionRequirement)
  case unsupportedReference(package: String, reference: String)
  case resolutionFailed(ComposerResolutionProblem)
}

public struct ComposerResolvedPackage: Equatable, Sendable {
  public let package: ComposerRepositoryPackage
  public let parsedVersion: ComposerVersion

  public init(package: ComposerRepositoryPackage, parsedVersion: ComposerVersion) {
    self.package = package
    self.parsedVersion = parsedVersion
  }
}

public struct ComposerResolvedAlias: Equatable, Sendable {
  public let package: String
  public let version: String
  public let alias: String
  public let normalizedAlias: String
  let declaredByRoot: Bool

  public init(package: String, version: String, alias: String, normalizedAlias: String) {
    self.init(package: package, version: version, alias: alias, normalizedAlias: normalizedAlias, declaredByRoot: true)
  }

  init(package: String, version: String, alias: String, normalizedAlias: String, declaredByRoot: Bool) {
    self.package = package
    self.version = version
    self.alias = alias
    self.normalizedAlias = normalizedAlias
    self.declaredByRoot = declaredByRoot
  }
}

public struct ComposerResolutionResult: Equatable, Sendable {
  /// Packages sorted by package name for reproducible lockfile generation.
  public let packages: [ComposerResolvedPackage]
  public let aliases: [ComposerResolvedAlias]
  let runtimePackageNames: Set<String>?

  public init(
    packages: [ComposerResolvedPackage],
    aliases: [ComposerResolvedAlias] = []
  ) {
    self.init(packages: packages, aliases: aliases, runtimePackageNames: nil)
  }

  init(
    packages: [ComposerResolvedPackage], aliases: [ComposerResolvedAlias], runtimePackageNames: Set<String>?
  ) {
    self.packages = packages
    self.aliases = aliases
    self.runtimePackageNames = runtimePackageNames
  }
}

public enum ComposerResolutionEvent: Equatable, Sendable {
  case evaluatingPackage(name: String, candidateCount: Int)
  case tryingVersion(package: String, version: String)
  case backtracking(package: String, version: String)
}

/// Resolves Composer package rules using a native SAT solver.
public actor ComposerDependencyResolver {
  private let source: any ComposerPackageSource
  private let platform: ComposerResolutionPlatform

  public init(source: any ComposerPackageSource, platform: ComposerResolutionPlatform = .empty) {
    self.source = source
    self.platform = platform
  }

  public func resolve(
    requirements: [String: String],
    minimumStability: ComposerStability = .stable,
    preferStable: Bool = false,
    progress: (@Sendable (ComposerResolutionEvent) async -> Void)? = nil
  ) async throws -> ComposerResolutionResult {
    let roots = requirements.sorted { $0.key < $1.key }.map {
      ComposerResolutionRequirement(package: $0.key, constraint: $0.value)
    }
    return try await resolve(
      roots: roots, runtime: roots, conflicts: [], fixedLinks: [:], occupiedNames: [],
      minimumStability: minimumStability, preferStable: preferStable, progress: progress
    )
  }

  public func resolve(
    manifest: ComposerManifest,
    includeDevelopmentRequirements: Bool = false,
    progress: (@Sendable (ComposerResolutionEvent) async -> Void)? = nil
  ) async throws -> ComposerResolutionResult {
    let runtime = try manifest.orderedRequirements(in: .runtime)
    let development = includeDevelopmentRequirements ? try manifest.orderedRequirements(in: .development) : []
    let runtimeNames = Set(runtime.map(\.0))
    let developmentVersions = Dictionary(uniqueKeysWithValues: development)
    let roots = runtime.map { ($0.0, developmentVersions[$0.0] ?? $0.1) }
      + development.filter { !runtimeNames.contains($0.0) }
    var occupiedNames = Set(try manifest.requirements(in: .replace).keys)
    if let name = manifest.name { occupiedNames.insert(name) }

    return try await resolve(
      roots: roots.map { .init(package: $0.0, constraint: $0.1) },
      runtime: runtime.map { .init(package: $0.0, constraint: $0.1) },
      conflicts: manifest.orderedRequirements(in: .conflict).map { .init(package: $0.0, constraint: $0.1) },
      fixedLinks: manifest.fixedLinks(), occupiedNames: occupiedNames,
      minimumStability: Self.parseStability(manifest.minimumStability ?? "stable"),
      preferStable: manifest.preferStable ?? false, progress: progress
    )
  }

  private func resolve(
    roots: [ComposerResolutionRequirement],
    runtime: [ComposerResolutionRequirement],
    conflicts: [ComposerResolutionRequirement],
    fixedLinks: [String: ComposerConstraint],
    occupiedNames: Set<String>,
    minimumStability: ComposerStability,
    preferStable: Bool,
    progress: (@Sendable (ComposerResolutionEvent) async -> Void)?
  ) async throws -> ComposerResolutionResult {
    try Task.checkCancellation()
    let rootLinks = try roots.map(ComposerSolverLink.init)
    let runtimeLinks = try runtime.map(ComposerSolverLink.init)
    var pool = ComposerSolverPool(
      source: source, platform: platform, roots: rootLinks, fixedLinks: fixedLinks,
      occupiedNames: occupiedNames, minimumStability: minimumStability, preferStable: preferStable,
      aliases: try Self.inlineAliases(from: roots), rootConflicts: try conflicts.map(ComposerSolverLink.init)
    )
    try await pool.load()
    let selected = try await pool.solve(rootLinks, progress: progress)
    let production: Set<Int>
    if rootLinks == runtimeLinks {
      production = selected
    } else {
      do {
        production = try await pool.solve(runtimeLinks, allowed: selected)
      } catch let ComposerDependencyResolverError.resolutionFailed(problem) {
        let conflictingRoots = (runtime + roots).filter { $0.package == problem.package }
        guard Set(conflictingRoots.map(\.constraint)).count > 1 else {
          throw ComposerDependencyResolverError.resolutionFailed(problem)
        }
        throw ComposerDependencyResolverError.resolutionFailed(
          ComposerResolutionProblem(
            package: problem.package, reason: problem.reason,
            requirements: conflictingRoots, availableVersions: problem.availableVersions
          )
        )
      }
    }

    let references = Dictionary(roots.compactMap { requirement -> (String, String)? in
      let value = requirement.constraint.components(separatedBy: " as ")[0]
      guard let marker = value.lastIndex(of: "#"),
        Self.stabilityFlag(in: value) == .development,
        value[value.index(after: marker)...].wholeMatch(of: /[a-fA-F0-9]+/) != nil
      else { return nil }
      return (requirement.package, String(value[value.index(after: marker)...]))
    }, uniquingKeysWith: { first, _ in first })
    let candidates = selected.map { pool.candidates[$0 - 1] }.sorted { $0.package.name < $1.package.name }
    let packages = try candidates.map { candidate in
      let package = try references[candidate.package.name].map { reference in
        try candidate.package.pinning(reference: reference)
      } ?? candidate.package
      return ComposerResolvedPackage(package: package, parsedVersion: candidate.version)
    }
    return ComposerResolutionResult(
      packages: packages, aliases: candidates.compactMap(\.alias),
      runtimePackageNames: Set(production.map { pool.candidates[$0 - 1].package.name })
    )
  }

  static func inlineAliases(from requirements: [ComposerResolutionRequirement]) throws
    -> [String: ComposerResolvedAlias]
  {
    var aliases: [String: ComposerResolvedAlias] = [:]
    for requirement in requirements {
      let parts = requirement.constraint.components(separatedBy: " as ")
      guard parts.count > 1 else { continue }
      guard parts.count == 2, let base = parts[0].split(separator: "#").first,
        let original = try? ComposerVersion(String(base)),
        let alias = parseBranchAlias(parts[1]) ?? (try? ComposerVersion(parts[1]))
      else { throw ComposerDependencyResolverError.invalidConstraint(requirement) }
      aliases[requirement.package] = ComposerResolvedAlias(
        package: requirement.package, version: original.normalized,
        alias: parts[1], normalizedAlias: alias.normalized
      )
    }
    return aliases
  }

  static func parseBranchAlias(_ value: String) -> ComposerVersion? {
    var normalized = value.lowercased()
    guard normalized.hasSuffix("-dev") else {
      return nil
    }
    normalized.removeLast(4)
    let components = normalized.split(separator: ".", omittingEmptySubsequences: false)
    guard !components.isEmpty, components.count <= 4 else {
      return nil
    }
    var numbers: [Int] = []
    var foundWildcard = false
    for component in components {
      if component == "x" || component == "*" {
        foundWildcard = true
        numbers.append(9_999_999)
      } else if !foundWildcard, let number = Int(component) {
        numbers.append(number)
      } else {
        return nil
      }
    }
    guard foundWildcard else {
      return nil
    }
    while numbers.count < 4 {
      numbers.append(9_999_999)
    }
    return ComposerVersion(
      major: numbers[0],
      minor: numbers[1],
      patch: numbers[2],
      build: numbers[3],
      stability: .development
    )
  }

  static func stabilityFlag(in constraint: String) -> ComposerStability? {
    let explicit = constraint.split { $0 == "|" || $0 == "," || $0.isWhitespace }.compactMap { part in
      part.split(separator: "@").dropFirst().last.flatMap { try? parseStability(String($0)) }
    }
    if let minimum = explicit.min() { return minimum }
    let original = constraint.components(separatedBy: " as ")[0]
    return original.split { $0 == "|" || $0 == "," || $0.isWhitespace }.compactMap { item in
      guard let value = item.drop(while: { "^~<>=!".contains($0) }).split(separator: "#").first else {
        return nil
      }
      if value.hasSuffix("-dev") { return ComposerStability.development }
      let stability = (try? ComposerVersion(String(value)))?.stability
      return stability == .stable ? nil : stability
    }.min()
  }

  static func parseStability(_ value: String) throws -> ComposerStability {
    switch value.lowercased() {
    case "dev": .development
    case "alpha": .alpha
    case "beta": .beta
    case "rc": .releaseCandidate
    case "stable": .stable
    default: throw ComposerConstraintError.invalidToken(value)
    }
  }
}
