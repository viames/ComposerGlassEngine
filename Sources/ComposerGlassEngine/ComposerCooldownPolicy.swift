import Foundation

struct ComposerAuditCooldown: Hashable, Sendable {
  let releaseDate: String
  let availableIn: String
  let source: String
}

struct ComposerCooldownPolicy: Sendable {
  enum ConfigurationError: Error, Equatable {
    case invalidPeriod
  }

  private let cutoff: Date
  private let now: Date
  private let duration: TimeInterval
  private let ignored: [(pattern: String, constraint: ComposerConstraint?)]

  init?(manifest: ComposerManifest, scope: ComposerPolicyScope = .update, now: Date = Date()) throws {
    guard let config = manifest["config"]?.objectValue?["policy"]?.objectValue?["cooldown"]?.objectValue,
      scope != .update || config["block"] != .bool(false),
      let rawPeriod = config["period"], rawPeriod != .null, rawPeriod != .string("")
    else { return nil }
    let seconds = try Self.seconds(for: rawPeriod)
    guard seconds > 0 else { return nil }
    cutoff = now.addingTimeInterval(-seconds)
    self.now = now
    duration = seconds

    let ignore = config["ignore"]
    var rules: [(String, ComposerConstraint?)] = (ignore?.arrayValue ?? []).compactMap {
      $0.stringValue.map { ($0, nil) }
    }
    for (name, value) in ignore?.objectValue ?? [:] {
      for rule in value.arrayValue ?? [value] {
        let fields = rule.objectValue
        let scopeKey = scope == .audit ? "on-audit" : "on-block"
        guard fields?[scopeKey] != .bool(false) else { continue }
        let constraint = try fields?["constraint"]?.stringValue.map(ComposerConstraint.parse)
        rules.append((name, constraint))
      }
    }
    ignored = rules
  }

  func withholds(_ package: ComposerRepositoryPackage) -> Bool {
    withholds(name: package.name, version: package.normalizedVersion ?? package.version, fields: package.fields)
  }

  func withholds(_ package: ComposerLockedPackage) -> Bool {
    withholds(name: package.name, version: package.version, fields: package.fields)
  }

  func auditInformation(for package: ComposerLockedPackage) -> ComposerAuditCooldown? {
    let version = (try? ComposerVersion(package.version)) ?? ComposerDependencyResolver.parseBranchAlias(package.version)
    guard version?.stability != .development, withholds(package) else { return nil }
    let formatter = ISO8601DateFormatter()
    let published = package["published-time"]?.stringValue.flatMap { formatter.date(from: $0) }
    let release = package["time"]?.stringValue.flatMap { formatter.date(from: $0) }
    guard let date = published ?? release else { return nil }
    let remaining = Int(max(0, date.addingTimeInterval(duration).timeIntervalSince(now)))
    let days = remaining / 86_400
    let hours = (remaining / 3_600) % 24
    let minutes = (remaining / 60) % 60
    var components: [String] = []
    if days > 0 { components.append("\(days) day\(days == 1 ? "" : "s")") }
    if hours > 0 { components.append("\(hours) hour\(hours == 1 ? "" : "s")") }
    if components.isEmpty, minutes > 0 { components.append("\(minutes) minute\(minutes == 1 ? "" : "s")") }
    return .init(
      releaseDate: formatter.string(from: date).replacingOccurrences(of: "Z", with: "+00:00"),
      availableIn: components.isEmpty ? "less than a minute" : components.joined(separator: " "),
      source: published == nil ? "time" : "published-time"
    )
  }

  private func withholds(name: String, version: String, fields: [String: JSONValue]) -> Bool {
    let dates = ISO8601DateFormatter()
    let published = fields["published-time"]?.stringValue.flatMap { dates.date(from: $0) }
    let released = fields["time"]?.stringValue.flatMap { dates.date(from: $0) }
    guard let date = published ?? released, date > cutoff else { return false }
    let parsed = try? ComposerVersion(version)
    return !ignored.contains { rule in
      let pattern = NSRegularExpression.escapedPattern(for: rule.pattern)
        .replacingOccurrences(of: #"\*"#, with: ".*")
      guard name.range(of: "^\(pattern)$", options: .regularExpression) != nil else { return false }
      guard let constraint = rule.constraint else { return true }
      return parsed.map { constraint.matches($0) } ?? false
    }
  }

  private static func seconds(for value: JSONValue) throws -> TimeInterval {
    if case .number(let seconds) = value, seconds >= 0, seconds.rounded() == seconds {
      return seconds
    }
    guard let string = value.stringValue else { throw ConfigurationError.invalidPeriod }
    if let seconds = UInt64(string), string.allSatisfy(\.isNumber) { return Double(seconds) }
    let pattern = /^(\d+)\s*(second|minute|hour|day|week)s?$/
    let units: [Substring: Double] = ["second": 1, "minute": 60, "hour": 3_600, "day": 86_400, "week": 604_800]
    guard let match = string.wholeMatch(of: pattern),
      let amount = Double(match.1), let unit = units[match.2], (amount * unit).isFinite
    else { throw ConfigurationError.invalidPeriod }
    return amount * unit
  }
}
