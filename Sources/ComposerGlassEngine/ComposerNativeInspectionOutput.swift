import Foundation

public enum ComposerNativeInspectionOutput {
  public static func showJSON(_ packages: [ComposerNativePackageInfo]) -> Data {
    packageJSON(packages.map { row(for: $0) }, hadInstalledPackages: !packages.isEmpty)
  }

  public static func outdatedJSON(
    _ packages: [ComposerNativeOutdatedPackage], hadInstalledPackages: Bool, now: Date = Date()
  ) -> Data {
    let rows = packages.map { entry in
      var fields = row(for: entry.package)
      fields.removeLast(2)
      fields += [
        ("release-age", .string(releaseAge(entry.package.releasedAt, now: now))),
        ("release-date", .string(entry.package.releasedAt ?? "")),
        ("latest", .string(entry.latestVersion)),
      ]
      if entry.latestVersion != "[none matched]" {
        fields.append(("latest-release-date", .string(entry.latestReleaseDate ?? "")))
      }
      fields.append(("latest-status", .string(entry.latestStatus)))
      fields.append(("description", entry.package.description.map(JSONValue.string) ?? .null))
      if entry.abandoned != .bool(false) {
        let replacement = entry.abandoned.stringValue.map { "Use " + $0 + " instead" }
          ?? "No replacement was suggested"
        let name = entry.package.name
        fields.append(("warning", .string("Package \(name) is abandoned, you should avoid using it. \(replacement).")))
      }
      fields.append(("abandoned", entry.abandoned))
      return fields
    }
    return packageJSON(rows, hadInstalledPackages: hadInstalledPackages)
  }

  public static func showText(_ packages: [ComposerNativePackageInfo], width: Int = 80) -> String {
    let rows = packages.map { TableRow(
      name: $0.name, version: textVersion($0.displayVersion), latest: "", description: $0.description
    ) }
    return table(rows, sizing: rows, width: width)
  }

  public static func outdatedText(
    _ packages: [ComposerNativeOutdatedPackage], direct: Bool, width: Int = 80
  ) -> String {
    let rows = packages.map { entry in
      let mark = ["up-to-date": "=", "semver-safe-update": "!", "update-possible": "~", "cooldown": "c"][
        entry.latestStatus
      ] ?? "~"
      return TableRow(
        name: entry.package.name, version: textVersion(entry.package.displayVersion),
        latest: mark + " " + textVersion(entry.latestVersion), description: entry.package.description
      )
    }
    return table(zip(packages, rows).compactMap { package, row in package.package.directRequirement == direct ? row : nil },
      sizing: rows, width: width)
  }

  private static func row(for package: ComposerNativePackageInfo) -> [(String, JSONValue)] {
    [
      ("name", .string(package.name)),
      ("direct-dependency", .bool(package.directRequirement)),
      ("homepage", package.homepage.map(JSONValue.string) ?? .null),
      ("source", package.source.map(JSONValue.string) ?? .null),
      ("version", .string(package.displayVersion)),
      ("description", package.description.map(JSONValue.string) ?? .null),
      ("abandoned", .bool(false)),
    ]
  }

  private static func packageJSON(
    _ rows: [[(String, JSONValue)]], hadInstalledPackages: Bool
  ) -> Data {
    if !hadInstalledPackages { return Data("[]\n".utf8) }
    var keyOrders: [String: [String]] = [:]
    let packages = rows.enumerated().map { index, fields in
      keyOrders["/installed/\(index)"] = fields.map(\.0)
      return JSONValue.object(Dictionary(uniqueKeysWithValues: fields))
    }
    return ComposerJSONWriter.data(.object(["installed": .array(packages)]), keyOrders: keyOrders)
  }

  private static func releaseAge(_ timestamp: String?, now: Date) -> String {
    guard let timestamp, let date = ISO8601DateFormatter().date(from: timestamp) else { return "" }
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = TimeZone(secondsFromGMT: 0)!
    if calendar.isDate(date, inSameDayAs: now) { return "from today" }
    let start = min(date, now)
    let end = max(date, now)
    let days = calendar.dateComponents([.day], from: start, to: end).day ?? 0
    if days < 7 { return "from this week" }
    if days < 14 { return "from last week" }
    let age = calendar.dateComponents([.year, .month], from: start, to: end)
    let years = age.year ?? 0
    let months = age.month ?? 0
    if months == 0 && days < 31 { return "\(days / 7) weeks old" }
    if years == 0 { return "\(months) month\(months == 1 ? "" : "s") old" }
    return "\(years) year\(years == 1 ? "" : "s") old"
  }

  private struct TableRow {
    let name: String
    let version: String
    let latest: String
    let description: String?
  }

  private static func table(_ rows: [TableRow], sizing: [TableRow], width: Int) -> String {
    func maximum(_ field: KeyPath<TableRow, String>) -> Int {
      sizing.map { $0[keyPath: field].utf8.count }.max() ?? 0
    }
    func pad(_ field: String, to length: Int) -> String {
      field + String(repeating: " ", count: max(0, length - field.utf8.count))
    }
    let nameWidth = maximum(\.name)
    let versionWidth = maximum(\.version)
    let latestWidth = maximum(\.latest)
    let latestForFit = max(0, latestWidth - 2)
    let total = nameWidth + versionWidth + latestForFit
    let versionFits = nameWidth + versionWidth + 3 <= width
    let latestFits = latestWidth > 0 && total + 3 <= width
    let descriptionFits = total + 24 <= width
    return rows.map { row in
      var line = versionFits || latestFits || descriptionFits ? pad(row.name, to: nameWidth) : row.name
      if versionFits { line += " " + (latestFits || descriptionFits ? pad(row.version, to: versionWidth) : row.version) }
      if latestFits { line += " " + (descriptionFits ? pad(row.latest, to: latestWidth) : row.latest) }
      if descriptionFits, let description = row.description {
        let first = description.split(whereSeparator: \.isNewline).first.map(String.init) ?? ""
        let remaining = width - nameWidth - versionWidth - 4 - (latestFits ? latestWidth : 0)
        if remaining > 0 {
          line += " " + truncateDescription(first, to: remaining)
        }
      }
      return line + "\n"
    }.joined()
  }

  private static let wideCharacters = try! NSRegularExpression(pattern: #"[\p{ea=W}\p{ea=F}]"#)

  private static func truncateDescription(_ value: String, to limit: Int) -> String {
    let widths = value.unicodeScalars.map { scalar in
      if scalar.isASCII { return 1 }
      let character = String(scalar)
      let range = NSRange(character.startIndex..<character.endIndex, in: character)
      return wideCharacters.firstMatch(in: character, range: range) == nil ? 1 : 2
    }
    if widths.reduce(0, +) <= limit { return value }
    var prefix = String.UnicodeScalarView()
    var remaining = limit - 3
    for (scalar, width) in zip(value.unicodeScalars, widths) {
      if width > remaining { break }
      prefix.append(scalar)
      remaining -= width
    }
    return String(prefix) + "..."
  }

  private static func textVersion(_ version: String) -> String {
    String(version.drop(while: { $0 == "v" }))
  }
}
