import Foundation

public struct ComposerPolicyFinding: Hashable, Sendable {
  public let package: String
  public let version: String
  public let policy: String
  public let identifier: String?
  public let detail: String?
  let constraint: String?
  let url: String?
  let source: String?
  let cooldown: ComposerAuditCooldown?

  init(
    package: String, version: String, policy: String, identifier: String? = nil, detail: String? = nil,
    constraint: String? = nil, url: String? = nil, source: String? = nil, cooldown: ComposerAuditCooldown? = nil
  ) {
    self.package = package
    self.version = version
    self.policy = policy
    self.identifier = identifier
    self.detail = detail
    self.constraint = constraint
    self.url = url
    self.source = source
    self.cooldown = cooldown
  }
}

actor ComposerPolicyEvaluator {
  private let repository: ComposerRepositoryClient?
  private let transport: any ComposerRepositoryTransport
  private let policy: ComposerProjectPolicy
  private var summaries: Task<[String: JSONValue]?, Error>?
  private var documents: [String: Task<[String: JSONValue], Error>] = [:]
  private var advisoryRequests: [String: Task<[ComposerSecurityAdvisory], Error>] = [:]
  private var sourceRequests: [String: Task<[JSONValue], Error>] = [:]
  private(set) var incomplete = false

  init(
    policy: ComposerProjectPolicy, repository: ComposerRepositoryClient?,
    transport: any ComposerRepositoryTransport = URLSessionComposerRepositoryTransport()
  ) {
    self.policy = policy
    self.repository = repository
    self.transport = transport
  }

  func applying(
    to packages: [ComposerRepositoryPackage], scope: ComposerPolicyScope
  ) async throws -> [ComposerRepositoryPackage] {
    guard let first = packages.first,
      policy.advisories.active(in: scope) || policy.cooldown != nil ||
        policy.filterLists.values.contains(where: { $0.active(in: scope) })
    else { return packages }
    let packageNames = Set(packages.flatMap { package in
      [package.name] + ((try? package.replaces()).map { Array($0.keys) } ?? [])
    })
    var advisories: [String: [(ComposerSecurityAdvisory, ComposerConstraint?)]] = [:]
    if policy.advisories.active(in: scope) {
      for name in packageNames.sorted() {
        let loaded = try await tolerateUnavailable(in: scope, fallback: []) {
          try await self.blockingAdvisories(for: name)
        }
        advisories[name] = loaded.map { ($0, try? ComposerConstraint.parse($0.affectedVersions)) }
      }
    }
    let filters = try await filterEntries(for: first.name, in: scope)
    return try packages.map { package in
      try Task.checkCancellation()
      var package = package
      let normalized = try? ComposerVersion(package.normalizedVersion ?? package.version)
      let isNamedBranch = package.version.lowercased().hasPrefix("dev-")
      if let normalized, !isNamedBranch {
        let names = [package.name] + ((try? package.replaces()).map { Array($0.keys) } ?? [])
        if names.contains(where: { name in
          (advisories[name] ?? []).contains { advisory, constraint in
            constraint?.matches(normalized) != false
              && !policy.ignoresAdvisory(advisory, version: normalized, scope: scope)
          }
        }) {
          package.blockedByPolicy = "advisories"
        }
      }
      if package.blockedByPolicy == nil, policy.advisories.block,
        policy.abandoned.active(in: scope), Self.isAbandoned(package["abandoned"]),
        !policy.abandoned.ignores(package.name, version: normalized, in: scope)
      {
        package.blockedByPolicy = "abandoned"
      }
      if package.blockedByPolicy == nil, scope == .update, policy.cooldown?.withholds(package) == true {
        package.blockedByPolicy = "cooldown"
      }
      if package.blockedByPolicy == nil {
        package.blockedByPolicy = filters.first(where: { $0.matches(normalized) })?.list
      }
      return package
    }
  }

  func filterFindings(for package: ComposerLockedPackage, in scope: ComposerPolicyScope) async throws
    -> [ComposerPolicyFinding]
  {
    let version = try? ComposerVersion(package.version)
    let entries = try await filterEntries(for: package.name, in: scope)
    return entries.filter { $0.matches(version) }.map {
      ComposerPolicyFinding(
        package: package.name, version: package.version, policy: $0.list, identifier: $0.id,
        detail: $0.detail, constraint: $0.constraintText, url: $0.url, source: $0.source
      )
    }
  }

  private func blockingAdvisories(for name: String) async throws -> [ComposerSecurityAdvisory] {
    guard let repository else { return [] }
    let index = try await repository.loadIndex()
    guard let configuration = index["security-advisories"]?.objectValue else { return [] }
    let document = try await metadata(for: name)
    let partial = try (document["security-advisories"]?.arrayValue ?? []).map { value in
      guard let fields = value.objectValue, let id = fields["advisoryId"]?.stringValue,
        let affected = fields["affectedVersions"]?.stringValue
      else { throw ComposerPolicyError.invalidResponse }
      return ComposerSecurityAdvisory(
        advisoryID: id, packageName: name, title: "", link: nil, cve: nil,
        affectedVersions: affected, reportedAt: nil, severity: nil, sources: [],
        constraintEvaluationSupported: (try? ComposerConstraint.parse(affected)) != nil
      )
    }
    if configuration["metadata"] == .bool(true),
      (partial.isEmpty || !policy.needsDetailedAdvisories(in: .update))
    {
      return partial
    }
    guard let rawURL = configuration["api-url"]?.stringValue, let url = URL(string: rawURL) else {
      return partial
    }
    if let request = advisoryRequests[name] { return try await request.value }
    let request = Task {
      try await ComposerSecurityAdvisoryClient(endpoint: url, transport: transport).advisories(for: [name])
    }
    advisoryRequests[name] = request
    return try await request.value
  }

  private struct FilterEntry: Sendable {
    let list: String
    let constraint: ComposerConstraint
    let constraintText: String
    let id: String?
    let detail: String?
    let source: String?
    let url: String?
    let settings: ComposerPolicySettings
    let scope: ComposerPolicyScope
    let package: String

    func matches(_ version: ComposerVersion?) -> Bool {
      let ignored = settings.ignores(package, version: version, in: scope)
        || source.map(settings.ignoredSources.contains) == true
      return !ignored && (version.map(constraint.matches) ?? false)
    }
  }

  private func filterEntries(for package: String, in scope: ComposerPolicyScope) async throws -> [FilterEntry] {
    let active = policy.filterLists.filter { $0.value.active(in: scope) }
    guard !active.isEmpty else { return [] }
    var result: [FilterEntry] = []
    let entries: [String: JSONValue] = try await tolerateUnavailable(in: scope, fallback: [:]) {
      try await self.repositoryEntries(for: package, names: Set(active.keys))
    }
    for (name, settings) in active.sorted(by: { $0.key < $1.key }) {
      var rows = entries[name]?.arrayValue ?? []
      for source in settings.sources {
        rows += try await tolerateUnavailable(in: scope, fallback: []) {
          try await self.customEntries(at: source, list: name, package: package)
        }
      }
      for row in rows {
        guard let fields = row.objectValue, let text = fields["constraint"]?.stringValue,
          fields["package"]?.stringValue == nil || fields["package"]?.stringValue == package
        else { continue }
        result.append(FilterEntry(
          list: name, constraint: try ComposerConstraint.parse(text), constraintText: text, id: fields["id"]?.stringValue,
          detail: fields["reason"]?.stringValue,
          source: fields["source"]?.stringValue, url: fields["url"]?.stringValue,
          settings: settings, scope: scope, package: package
        ))
      }
    }
    return result
  }

  private func repositoryEntries(for package: String, names: Set<String>) async throws -> [String: JSONValue] {
    guard let repository else { return [:] }
    let index = try await repository.loadIndex()
    guard let filters = index["filter"]?.objectValue else { return [:] }
    let advertised = Set(filters["lists"]?.objectValue?.keys.map { $0 } ?? [])
    guard !names.intersection(advertised).isEmpty else { return [:] }
    if summaries == nil {
      summaries = Task { try await repository.policyFilterSummary() }
    }
    if let summary = try await summaries?.value,
      !names.contains(where: { summary[$0]?.objectValue?[package] != nil })
    {
      return [:]
    }
    if filters["metadata"] == .bool(true) {
      return try await metadata(for: package)["filter"]?.objectValue ?? [:]
    }
    guard let api = filters["api-url"]?.stringValue, let url = URL(string: api) else { return [:] }
    let json = try await requestEntries(at: url, lists: Array(names.intersection(advertised)).sorted(), package: package)
    return json.objectValue ?? [:]
  }

  private func metadata(for package: String) async throws -> [String: JSONValue] {
    guard let repository else { return [:] }
    if let request = documents[package] { return try await request.value }
    let request = Task { try await repository.policyDocument(named: package) }
    documents[package] = request
    return try await request.value
  }

  private func customEntries(at url: URL, list: String, package: String) async throws -> [JSONValue] {
    let key = [url.absoluteString, list, package].joined(separator: "\n")
    if let request = sourceRequests[key] { return try await request.value }
    let request = Task {
      try await requestEntries(at: url, lists: [list], package: package).arrayValue ?? []
    }
    sourceRequests[key] = request
    return try await request.value
  }

  private func requestEntries(at url: URL, lists: [String], package: String) async throws -> JSONValue {
    guard url.scheme == "https", url.host != nil, url.user == nil, url.password == nil else {
      throw ComposerPolicyError.invalidResponse
    }
    var request = URLRequest(url: url, timeoutInterval: 10)
    request.httpMethod = "POST"
    request.setValue("application/json", forHTTPHeaderField: "Content-Type")
    request.httpBody = try JSONEncoder().encode(["packages": ["pkg://composer/" + package], "lists": lists])
    let response = try await transport.response(for: request)
    guard response.statusCode == 200, response.finalURL.scheme == "https",
      let entries = try JSONDecoder().decode(JSONValue.self, from: response.data).objectValue?["filter"]
    else { throw ComposerPolicyError.invalidResponse }
    return entries
  }

  private func tolerateUnavailable<T: Sendable>(
    in scope: ComposerPolicyScope, fallback: T, loading: () async throws -> T
  ) async throws -> T {
    do { return try await loading() }
    catch {
      try Task.checkCancellation()
      guard policy.ignoreUnreachable.contains(scope) else { throw error }
      incomplete = true
      return fallback
    }
  }

  static func isAbandoned(_ value: JSONValue?) -> Bool {
    value == .bool(true) || value?.stringValue?.isEmpty == false
  }
}
