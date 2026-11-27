import Foundation

public enum ComposerSecurityAdvisoryError: Error, Equatable, Sendable {
  case invalidEndpoint
  case insecureEndpoint(URL)
  case unexpectedStatus(Int)
  case invalidResponse
  case noInstalledPackages
  case validLockRequired
}

public enum ComposerNativeAuditStatus: Equatable, Sendable {
  case completed
  case missingPackages
  case noPackages
  case noDirectPackages
}

public struct ComposerNativeAuditResult: Equatable, Sendable {
  public let advisories: [ComposerSecurityAdvisory]
  public let ignoredAdvisories: [ComposerSecurityAdvisory]
  public let findings: [ComposerPolicyFinding]
  public let incomplete: Bool
  public let checkedAdvisories: Bool
  public let exitCode: Int32
  public let status: ComposerNativeAuditStatus
  public let policiesEnabled: Bool
}

public struct ComposerSecurityAdvisorySource: Equatable, Codable, Sendable {
  public let name: String
  public let remoteID: String

  private enum CodingKeys: String, CodingKey {
    case name
    case remoteID = "remoteId"
  }

  public init(name: String, remoteID: String) {
    self.name = name
    self.remoteID = remoteID
  }
}

public struct ComposerSecurityAdvisory: Equatable, Sendable {
  public let advisoryID: String
  public let packageName: String
  public let title: String
  public let link: URL?
  public let cve: String?
  public let affectedVersions: String
  public let reportedAt: String?
  public let severity: String?
  public let sources: [ComposerSecurityAdvisorySource]
  public let constraintEvaluationSupported: Bool
  public internal(set) var ignoreReason: String?

  public init(
    advisoryID: String,
    packageName: String,
    title: String,
    link: URL?,
    cve: String?,
    affectedVersions: String,
    reportedAt: String?,
    severity: String?,
    sources: [ComposerSecurityAdvisorySource],
    constraintEvaluationSupported: Bool,
    ignoreReason: String? = nil
  ) {
    self.advisoryID = advisoryID
    self.packageName = packageName
    self.title = title
    self.link = link
    self.cve = cve
    self.affectedVersions = affectedVersions
    self.reportedAt = reportedAt
    self.severity = severity
    self.sources = sources
    self.constraintEvaluationSupported = constraintEvaluationSupported
    self.ignoreReason = ignoreReason
  }

  func affects(_ version: ComposerVersion) -> Bool {
    guard !version.original.lowercased().hasPrefix("dev-") else { return false }
    return (try? ComposerConstraint.parse(affectedVersions))?.matches(version) != false
  }
}

/// HTTPS client for Packagist's documented anonymous security-advisory API.
public actor ComposerSecurityAdvisoryClient {
  private struct Payload: Decodable {
    let advisories: [String: [Advisory]]
  }

  private struct Advisory: Decodable {
    let advisoryId: String
    let packageName: String
    let title: String
    let link: String?
    let cve: String?
    let affectedVersions: String
    let sources: [ComposerSecurityAdvisorySource]?
    let reportedAt: String?
    let severity: String?
  }

  private let endpoint: URL
  private let transport: any ComposerRepositoryTransport
  private let policyRepository: ComposerRepositoryClient?

  public init(
    endpoint: URL = URL(string: "https://packagist.org/api/security-advisories/")!,
    transport: any ComposerRepositoryTransport = URLSessionComposerRepositoryTransport(),
    policyRepository: ComposerRepositoryClient? = nil
  ) throws {
    guard endpoint.scheme?.lowercased() == "https", endpoint.host != nil,
      endpoint.user == nil, endpoint.password == nil
    else {
      if endpoint.scheme?.lowercased() != "https" {
        throw ComposerSecurityAdvisoryError.insecureEndpoint(endpoint)
      }
      throw ComposerSecurityAdvisoryError.invalidEndpoint
    }
    self.endpoint = endpoint
    self.transport = transport
    self.policyRepository = policyRepository
  }

  public func audit(lockFile: ComposerLockFile) async throws -> [ComposerSecurityAdvisory] {
    let packages = try lockFile.packages() + lockFile.packages(in: .development)
    return try await audit(packages: packages)
  }

  private func audit(packages: [ComposerLockedPackage]) async throws -> [ComposerSecurityAdvisory] {
    let installed = Dictionary(packages.map { ($0.name, Self.auditVersions($0)) }, uniquingKeysWith: +)
    return try await advisories(for: installed.keys.sorted()).filter { advisory in
      installed[advisory.packageName]?.contains(where: advisory.affects) == true
    }
  }

  func advisories(for names: [String]) async throws -> [ComposerSecurityAdvisory] {
    var advisories: [ComposerSecurityAdvisory] = []
    for start in stride(from: 0, to: names.count, by: 50) {
      try Task.checkCancellation()
      let batch = Array(names[start..<min(start + 50, names.count)])
      let payload = try await load(packageNames: batch)
      for packageName in payload.advisories.keys.sorted() {
        guard batch.contains(packageName) else { continue }
        for advisory in payload.advisories[packageName] ?? [] {
          let constraint = try? ComposerConstraint.parse(advisory.affectedVersions)
          advisories.append(
            ComposerSecurityAdvisory(
              advisoryID: advisory.advisoryId,
              packageName: packageName,
              title: advisory.title,
              link: advisory.link.flatMap(URL.init(string:)),
              cve: advisory.cve,
              affectedVersions: advisory.affectedVersions,
              reportedAt: advisory.reportedAt,
              severity: advisory.severity,
              sources: advisory.sources ?? [],
              constraintEvaluationSupported: constraint != nil
            )
          )
        }
      }
    }
    return advisories
  }

  public func audit(projectDirectoryURL: URL) async throws -> [ComposerSecurityAdvisory] {
    let lockURL = projectDirectoryURL.appendingPathComponent("composer.lock")
    return try await audit(lockFile: ComposerLockFile.decode(from: Data(contentsOf: lockURL)))
  }

  public func auditInstalled(
    projectDirectoryURL: URL, locked: Bool = false, includeDevelopmentPackages: Bool = true,
    directOnly: Bool = false
  ) async throws -> ComposerNativeAuditResult {
    let manifest = try ComposerManifest.decode(
      from: Data(contentsOf: projectDirectoryURL.appendingPathComponent("composer.json"))
    )
    return try await auditInstalled(
      projectDirectoryURL: projectDirectoryURL, manifest: manifest, locked: locked,
      includeDevelopmentPackages: includeDevelopmentPackages, directOnly: directOnly
    )
  }

  func auditInstalled(
    projectDirectoryURL: URL, manifest: ComposerManifest, locked: Bool,
    includeDevelopmentPackages: Bool = true, directOnly: Bool = false
  ) async throws -> ComposerNativeAuditResult {
    let policy = try ComposerProjectPolicy(manifest: manifest)
    let runtime = Set(try manifest.requirements().keys)
    let development = includeDevelopmentPackages ? Set(try manifest.requirements(in: .development).keys) : []
    let roots = runtime.union(development)
    var packages: [ComposerLockedPackage]
    if locked {
      let url = projectDirectoryURL.appendingPathComponent("composer.lock")
      guard let data = try? Data(contentsOf: url),
        let lock = try? ComposerLockFile.decode(from: data)
      else { throw ComposerSecurityAdvisoryError.validLockRequired }
      packages = try lock.packages() + (includeDevelopmentPackages ? lock.packages(in: .development) : [])
    } else {
      packages = try ComposerInstalledRepository.read(
        in: projectDirectoryURL, manifest: manifest, onlyReadablePackages: true
      ).packages
      if !includeDevelopmentPackages {
        packages = try Self.productionPackages(packages, roots: runtime)
      }
    }
    if packages.isEmpty {
      return Self.emptyAudit(roots.isEmpty ? .noPackages : .missingPackages, policy: policy)
    }
    if directOnly {
      packages = try packages.filter { !roots.isDisjoint(with: try Self.packageNames($0)) }
      if packages.isEmpty { return Self.emptyAudit(.noDirectPackages, policy: policy) }
    }
    return try await audit(packages: packages, policy: policy, manifest: manifest)
  }

  private static func emptyAudit(_ status: ComposerNativeAuditStatus, policy: ComposerProjectPolicy) -> ComposerNativeAuditResult {
    ComposerNativeAuditResult(
      advisories: [], ignoredAdvisories: [], findings: [], incomplete: false, checkedAdvisories: false,
      exitCode: status == .missingPackages ? 1 : 0, status: status, policiesEnabled: policy.enabled
    )
  }

  private static func packageNames(_ package: ComposerLockedPackage) throws -> Set<String> {
    let metadata = try ComposerRepositoryPackage.decode(.object(package.fields), expectedName: package.name)
    return try Set([package.name]).union(metadata.provides().keys).union(metadata.replaces().keys)
  }

  private static func productionPackages(
    _ packages: [ComposerLockedPackage], roots: Set<String>
  ) throws -> [ComposerLockedPackage] {
    var byName: [String: [Int]] = [:]
    for (index, package) in packages.enumerated() {
      for name in try packageNames(package) { byName[name, default: []].append(index) }
    }
    var pending = Array(roots)
    var seen = Set<Int>()
    while let name = pending.popLast() {
      for index in byName[name] ?? [] where seen.insert(index).inserted {
        pending.append(contentsOf: try packages[index].requirements().keys)
      }
    }
    return packages.enumerated().compactMap { seen.contains($0.offset) ? $0.element : nil }
  }

  private static func auditVersions(_ package: ComposerLockedPackage) -> [ComposerVersion] {
    let version = package["version_normalized"]?.stringValue ?? package.version
    let alias = package["extra"]?.objectValue?["branch-alias"]?.objectValue?[package.version]?.stringValue
    return [version, alias].compactMap { value in
      guard let value else { return nil }
      return (try? ComposerVersion(value)) ?? ComposerDependencyResolver.parseBranchAlias(value)
    }
  }

  private func audit(
    packages: [ComposerLockedPackage], policy: ComposerProjectPolicy, manifest: ComposerManifest
  ) async throws -> ComposerNativeAuditResult {
    let evaluator = ComposerPolicyEvaluator(policy: policy, repository: policyRepository, transport: transport)
    let checkedAdvisories = policy.advisories.audit != .ignore
    var advisories: [ComposerSecurityAdvisory] = []
    var ignoredAdvisories: [ComposerSecurityAdvisory] = []
    var incomplete = false
    if checkedAdvisories {
      let versions = Dictionary(
        packages.map { ($0.name, try? ComposerVersion($0.version)) }, uniquingKeysWith: { first, _ in first }
      )
      do {
        for var advisory in try await audit(packages: packages) {
          if policy.ignoresAdvisory(advisory, version: versions[advisory.packageName] ?? nil, scope: .audit) {
            advisory.ignoreReason = policy.advisoryIgnoreReason(advisory, version: versions[advisory.packageName] ?? nil)
            ignoredAdvisories.append(advisory)
          } else {
            advisories.append(advisory)
          }
        }
      } catch {
        try Task.checkCancellation()
        guard policy.ignoreUnreachable.contains(.audit) else { throw error }
        incomplete = true
      }
    }

    let cooldown = policy.cooldownAudit == .ignore ? nil : try ComposerCooldownPolicy(manifest: manifest, scope: .audit)
    var findings: [ComposerPolicyFinding] = []
    for package in packages {
      try Task.checkCancellation()
      if policy.abandoned.audit != .ignore, ComposerPolicyEvaluator.isAbandoned(package["abandoned"]),
        !policy.abandoned.ignores(package.name, version: try? ComposerVersion(package.version), in: .audit)
      {
        findings.append(.init(
          package: package.name, version: package.version, policy: "abandoned",
          detail: package["abandoned"]?.stringValue
        ))
      }
      if let info = cooldown?.auditInformation(for: package) {
        findings.append(.init(package: package.name, version: package.version, policy: "cooldown", cooldown: info))
      }
      findings += try await evaluator.filterFindings(for: package, in: .audit)
    }
    var seen = Set<ComposerPolicyFinding>()
    findings = findings.filter { seen.insert($0).inserted }
    let modes = policy.filterLists.mapValues(\.audit)
      .merging(["abandoned": policy.abandoned.audit, "cooldown": policy.cooldownAudit]) { _, builtin in builtin }
    let failing = (policy.advisories.audit == .fail && !advisories.isEmpty)
      || findings.contains { modes[$0.policy] == .fail }
    let incompleteFilter = await evaluator.incomplete
    return ComposerNativeAuditResult(
      advisories: advisories,
      ignoredAdvisories: ignoredAdvisories,
      findings: findings,
      incomplete: incomplete || incompleteFilter,
      checkedAdvisories: checkedAdvisories,
      exitCode: failing ? 1 : 0,
      status: .completed,
      policiesEnabled: policy.enabled
    )
  }

  private func load(packageNames: [String]) async throws -> Payload {
    guard var components = URLComponents(url: endpoint, resolvingAgainstBaseURL: false) else {
      throw ComposerSecurityAdvisoryError.invalidEndpoint
    }
    components.queryItems = packageNames.map {
      URLQueryItem(name: "packages[]", value: $0)
    }
    guard let url = components.url else {
      throw ComposerSecurityAdvisoryError.invalidEndpoint
    }
    var request = URLRequest(url: url)
    request.httpMethod = "GET"
    request.setValue("application/json", forHTTPHeaderField: "Accept")
    request.setValue("ComposerGlassEngine/0.x", forHTTPHeaderField: "User-Agent")
    let response = try await transport.response(for: request)
    guard response.finalURL.scheme?.lowercased() == "https" else {
      throw ComposerSecurityAdvisoryError.insecureEndpoint(response.finalURL)
    }
    guard response.statusCode == 200 else {
      throw ComposerSecurityAdvisoryError.unexpectedStatus(response.statusCode)
    }
    do {
      return try JSONDecoder().decode(Payload.self, from: response.data)
    } catch {
      throw ComposerSecurityAdvisoryError.invalidResponse
    }
  }
}
