import Foundation

enum ComposerPolicyScope: String, Sendable {
  case audit, install, update
}

enum ComposerPolicyAuditMode: String, Sendable {
  case ignore, report, fail
}

public enum ComposerPolicyError: Error, Equatable, Sendable {
  case invalidConfiguration(String)
  case invalidResponse
  case blockedPackage(name: String, version: String, policy: String)
}

struct ComposerPolicyIgnoreRule: Sendable {
  let pattern: String
  let constraint: ComposerConstraint?
  let block: Bool
  let audit: Bool
  let reason: String?

  func applies(_ scope: ComposerPolicyScope) -> Bool {
    scope == .audit ? audit : block
  }

  func matches(_ name: String, version: ComposerVersion?, scope: ComposerPolicyScope) -> Bool {
    guard applies(scope) else { return false }
    let escaped = NSRegularExpression.escapedPattern(for: pattern)
      .replacingOccurrences(of: #"\*"#, with: ".*")
    guard name.range(of: "\\A" + escaped + "\\z", options: .regularExpression) != nil else {
      return false
    }
    return constraint.map { constraint in version.map(constraint.matches) ?? false } ?? true
  }

  static func parse(_ raw: JSONValue?, legacy: Bool = false) throws -> [Self] {
    let entries = raw?.objectValue?.sorted { $0.key < $1.key } ?? []
    let strings = raw?.arrayValue?.compactMap(\.stringValue) ?? []
    var rules = strings.map { Self(pattern: $0, constraint: nil, block: true, audit: true, reason: nil) }
    for (name, value) in entries {
      for entry in value.arrayValue ?? [value] {
        let fields = entry.objectValue ?? [:]
        let appliesTo = legacy ? fields["apply"]?.stringValue : nil
        let block = appliesTo != "audit" && fields["on-block"]?.boolValue != false
        let audit = appliesTo != "block" && fields["on-audit"]?.boolValue != false
        rules.append(
          Self(
            pattern: name,
            constraint: try fields["constraint"]?.stringValue.map(ComposerConstraint.parse),
            block: block,
            audit: audit,
            reason: entry.stringValue ?? fields["reason"]?.stringValue
          )
        )
      }
    }
    return rules
  }
}

struct ComposerPolicySettings: Sendable {
  let audit: ComposerPolicyAuditMode
  let block: Bool
  let blockScope: String
  let ignore: [ComposerPolicyIgnoreRule]
  let ignoredSources: Set<String>
  let sources: [URL]

  init(
    _ value: JSONValue?, name: String, defaultBlock: Bool, defaultScope: String = "update",
    defaultAudit: ComposerPolicyAuditMode = .fail, legacyIgnore: JSONValue? = nil
  ) throws {
    let enabled = value != .bool(false)
    let fields = value?.objectValue ?? [:]
    block = enabled && (fields["block"]?.boolValue ?? defaultBlock)
    if let rawAudit = fields["audit"], let mode = rawAudit.stringValue.flatMap(ComposerPolicyAuditMode.init) {
      audit = enabled ? mode : .ignore
    } else {
      guard fields["audit"] == nil else { throw ComposerPolicyError.invalidConfiguration(name + ".audit") }
      audit = enabled ? defaultAudit : .ignore
    }
    blockScope = fields["block-scope"]?.stringValue ?? defaultScope
    guard ["all", "install", "update"].contains(blockScope) else {
      throw ComposerPolicyError.invalidConfiguration(name + ".block-scope")
    }
    ignore = try ComposerPolicyIgnoreRule.parse(fields["ignore"] ?? legacyIgnore, legacy: legacyIgnore != nil)
    ignoredSources = Set(fields["ignore-source"]?.arrayValue?.compactMap(\.stringValue) ?? [])
    sources = try (fields["sources"]?.arrayValue ?? []).map {
      guard $0.objectValue?["type"]?.stringValue == "url",
        let text = $0.objectValue?["url"]?.stringValue,
        let url = URL(string: text), url.scheme == "https", url.host != nil,
        url.user == nil, url.password == nil
      else { throw ComposerPolicyError.invalidConfiguration(name + ".sources") }
      return url
    }
  }

  func active(in scope: ComposerPolicyScope) -> Bool {
    if scope == .audit { return audit != .ignore }
    return block && (blockScope == "all" || blockScope == scope.rawValue)
  }

  func ignores(_ package: String, version: ComposerVersion?, in scope: ComposerPolicyScope) -> Bool {
    ignore.contains { $0.matches(package, version: version, scope: scope) }
  }
}

struct ComposerProjectPolicy: Sendable {
  let enabled: Bool
  let advisories: ComposerPolicySettings
  let abandoned: ComposerPolicySettings
  let filterLists: [String: ComposerPolicySettings]
  let cooldown: ComposerCooldownPolicy?
  let cooldownAudit: ComposerPolicyAuditMode
  let ignoredAdvisoryIDs: [ComposerPolicyIgnoreRule]
  let ignoredSeverities: [ComposerPolicyIgnoreRule]
  let ignoreUnreachable: Set<ComposerPolicyScope>

  init(manifest: ComposerManifest) throws {
    let config = manifest["config"]?.objectValue ?? [:]
    let enabled = config["policy"] != .bool(false)
    self.enabled = enabled
    let policy = config["policy"]?.objectValue ?? [:]
    let legacy = config["audit"]?.objectValue ?? [:]
    let oldAdvisories = policy["advisories"] == nil
    let oldAbandoned = policy["abandoned"] == nil
    advisories = try ComposerPolicySettings(
      enabled ? policy["advisories"] : .bool(false),
      name: "advisories",
      defaultBlock: !oldAdvisories || legacy["block-insecure"] != .bool(false),
      legacyIgnore: oldAdvisories ? legacy["ignore"] : nil
    )
    abandoned = try ComposerPolicySettings(
      enabled ? policy["abandoned"] : .bool(false),
      name: "abandoned",
      defaultBlock: oldAbandoned && legacy["block-abandoned"] == .bool(true),
      defaultAudit: oldAbandoned
        ? legacy["abandoned"]?.stringValue.flatMap(ComposerPolicyAuditMode.init) ?? .fail : .fail,
      legacyIgnore: oldAbandoned ? legacy["ignore-abandoned"] : nil
    )
    let advisoryFields = policy["advisories"]?.objectValue ?? [:]
    ignoredAdvisoryIDs = try ComposerPolicyIgnoreRule.parse(
      oldAdvisories ? legacy["ignore"] : advisoryFields["ignore-id"], legacy: oldAdvisories
    )
    ignoredSeverities = try ComposerPolicyIgnoreRule.parse(
      oldAdvisories ? legacy["ignore-severity"] : advisoryFields["ignore-severity"], legacy: oldAdvisories
    )

    var lists: [String: ComposerPolicySettings] = [:]
    if enabled {
      lists["malware"] = try ComposerPolicySettings(
        policy["malware"], name: "malware", defaultBlock: true, defaultScope: "all"
      )
      for (name, value) in policy where !["advisories", "abandoned", "cooldown", "malware", "ignore-unreachable"].contains(name) {
        lists[name] = try ComposerPolicySettings(value, name: name, defaultBlock: true)
      }
    }
    filterLists = lists
    cooldown = enabled ? try ComposerCooldownPolicy(manifest: manifest) : nil
    let cooldownSettings = try ComposerPolicySettings(
      enabled ? policy["cooldown"] : .bool(false),
      name: "cooldown", defaultBlock: true, defaultAudit: .ignore
    )
    cooldownAudit = cooldownSettings.audit

    if let setting = policy["ignore-unreachable"] {
      if let scopes = setting.arrayValue {
        ignoreUnreachable = Set(scopes.compactMap { $0.stringValue.flatMap(ComposerPolicyScope.init) })
      } else {
        ignoreUnreachable = setting == .bool(true) ? [.audit, .install, .update] : []
      }
    } else {
      ignoreUnreachable = legacy["ignore-unreachable"] == .bool(true) ? [.audit] : [.install, .update]
    }
  }

  func needsDetailedAdvisories(in scope: ComposerPolicyScope) -> Bool {
    ignoredSeverities.contains { $0.applies(scope) }
      || ignoredAdvisoryIDs.contains { $0.applies(scope) && !$0.pattern.hasPrefix("PKSA-") && !$0.pattern.contains("/") }
  }

  func ignoresAdvisory(
    _ advisory: ComposerSecurityAdvisory, version: ComposerVersion?, scope: ComposerPolicyScope
  ) -> Bool {
    let names = [advisory.advisoryID, advisory.cve].compactMap { $0 } + advisory.sources.map(\.remoteID)
    return advisories.ignores(advisory.packageName, version: version, in: scope)
      || ignoredAdvisoryIDs.contains { rule in
        names.contains { rule.pattern == $0 && rule.applies(scope) }
      }
      || ignoredSeverities.contains { $0.pattern == advisory.severity && $0.applies(scope) }
  }

  func advisoryIgnoreReason(_ advisory: ComposerSecurityAdvisory, version: ComposerVersion?) -> String? {
    let remote = advisory.sources.lazy.compactMap { source in
      ignoredAdvisoryIDs.first { $0.pattern == source.remoteID && $0.audit }
    }.first
    let cve = ignoredAdvisoryIDs.first { $0.pattern == advisory.cve && $0.audit }
    let severity = ignoredSeverities.first { $0.pattern == advisory.severity && $0.audit }
    let id = ignoredAdvisoryIDs.first { $0.pattern == advisory.advisoryID && $0.audit }
    let package = advisories.ignore.first { $0.matches(advisory.packageName, version: version, scope: .audit) }
    if let remote { return remote.reason }
    if let cve { return cve.reason }
    if let severity { return severity.reason ?? severity.pattern + " severity is ignored" }
    if let id { return id.reason }
    return package?.reason
  }
}
