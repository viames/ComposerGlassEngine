import Foundation

public enum ComposerNativeAuditOutput {
  public static func json(_ audit: ComposerNativeAuditResult) -> Data? {
    guard audit.status == .completed else { return nil }
    var order: [String: [String]] = [:]
    var fields: [(String, JSONValue)] = []
    if audit.checkedAdvisories {
      fields.append(("advisories", advisories(audit.advisories, category: "advisories", order: &order)))
    }
    if !audit.ignoredAdvisories.isEmpty {
      fields.append(("ignored-advisories", advisories(audit.ignoredAdvisories, category: "ignored-advisories", order: &order)))
    }
    let abandoned = audit.findings.filter { $0.policy == "abandoned" }
    fields.append(("abandoned", orderedObject(
      abandoned.map { ($0.package, string($0.detail)) }, at: "/abandoned", order: &order
    )))
    let filter = Dictionary(grouping: audit.findings.filter { !["abandoned", "cooldown"].contains($0.policy) }, by: \.package)
    let filterEntries = filter.keys.sorted().map { package in
      let values = (filter[package] ?? []).enumerated().map { index, finding in
        orderedObject([
          ("packageName", .string(finding.package)), ("listName", .string(finding.policy)),
          ("constraint", string(finding.constraint)), ("url", string(finding.url)),
          ("reason", string(finding.detail)), ("id", string(finding.identifier)),
          ("source", string(finding.source)),
        ], at: "/filter/\(key(package))/\(index)", order: &order)
      }
      return (package, JSONValue.array(values))
    }
    fields.append(("filter", orderedObject(filterEntries, at: "/filter", order: &order)))
    let cooldown = audit.findings.compactMap { finding -> (String, JSONValue)? in
      guard let info = finding.cooldown else { return nil }
      return (finding.package, orderedObject([
        ("prettyVersion", .string(finding.version)), ("releaseDate", .string(info.releaseDate)),
        ("availableIn", .string(info.availableIn)), ("source", .string(info.source)),
      ], at: "/cooldown/\(key(finding.package))", order: &order))
    }
    fields.append(("cooldown", orderedObject(cooldown, at: "/cooldown", order: &order)))
    let result = orderedObject(fields, at: "", order: &order)
    return ComposerJSONWriter.data(result, keyOrders: order)
  }

  private static func advisories(
    _ advisories: [ComposerSecurityAdvisory], category: String, order: inout [String: [String]]
  ) -> JSONValue {
    let groups = Dictionary(grouping: advisories, by: \.packageName)
    let entries = groups.keys.sorted().map { name in
      let values = (groups[name] ?? []).enumerated().map { index, advisory in
        let path = "/\(category)/\(key(name))/\(index)"
        let sources = advisory.sources.enumerated().map { sourceIndex, source in
          orderedObject([
            ("name", .string(source.name)), ("remoteId", .string(source.remoteID)),
          ], at: path + "/sources/\(sourceIndex)", order: &order)
        }
        var fields: [(String, JSONValue)] = [
          ("advisoryId", .string(advisory.advisoryID)), ("packageName", .string(advisory.packageName)),
          ("affectedVersions", .string(advisory.affectedVersions)), ("title", .string(advisory.title)),
          ("cve", string(advisory.cve)), ("link", string(advisory.link?.absoluteString)),
          ("reportedAt", string(reportedAt(advisory.reportedAt))), ("sources", .array(sources)),
          ("severity", string(advisory.severity)),
        ]
        if let reason = advisory.ignoreReason { fields.append(("ignoreReason", .string(reason))) }
        return orderedObject(fields, at: path, order: &order)
      }
      return (name, JSONValue.array(values))
    }
    return orderedObject(entries, at: "/" + category, order: &order)
  }

  private static func orderedObject(
    _ fields: [(String, JSONValue)], at path: String, order: inout [String: [String]]
  ) -> JSONValue {
    if fields.isEmpty { return .array([]) }
    order[path] = fields.map(\.0)
    return .object(Dictionary(fields, uniquingKeysWith: { first, _ in first }))
  }

  private static func string(_ value: String?) -> JSONValue {
    value.map(JSONValue.string) ?? .null
  }

  private static func key(_ value: String) -> String {
    value.replacingOccurrences(of: "~", with: "~0").replacingOccurrences(of: "/", with: "~1")
  }

  private static func reportedAt(_ value: String?) -> String? {
    guard let value else { return nil }
    if value.count == 19, value[value.index(value.startIndex, offsetBy: 10)] == " " {
      let parts = value.split(separator: " ", maxSplits: 1)
      return parts.joined(separator: "T") + "+00:00"
    }
    if value.hasSuffix("Z") { return value.dropLast() + "+00:00" }
    return value
  }
}
