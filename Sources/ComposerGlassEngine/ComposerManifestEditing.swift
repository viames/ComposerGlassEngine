import Foundation

extension ComposerManifest {
  func applyingDependencyEdits(to data: Data, from original: ComposerManifest) throws -> Data {
    guard fields != original.fields else { return data }
    if var editor = ComposerRequirementEditor(data) {
      try? editor.apply(self, from: original)
      let updated = editor.encoded()
      if (try? Self.decode(from: updated)) == self { return updated }
    }
    return try encoded()
  }
}

private struct ComposerRequirementEditor {
  private typealias Member = JSONKeyOrderParser.Member

  private var contents: Data
  private let indentation: String
  private let newline: String

  init?(_ data: Data) {
    guard let text = String(data: data, encoding: .utf8)?
      .trimmingCharacters(in: .whitespacesAndNewlines),
      text.hasPrefix("{"), text.hasSuffix("}")
    else { return nil }
    newline = text.contains("\r\n") ? "\r\n" : "\n"
    indentation = text.firstMatch(of: /(?m)^([ \t]+)"/).map { String($0.1) } ?? "    "
    contents = Data((text == "{}" ? "{\(newline)}" : text).utf8)
  }

  func encoded() -> Data { contents + Data(newline.utf8) }

  mutating func apply(_ manifest: ComposerManifest, from original: ComposerManifest) throws {
    let sortPackages = manifest["config"]?.objectValue?["sort-packages"] == .bool(true)
    for section in [ComposerRequirementSection.runtime, .development] {
      let key = section.manifestKey
      guard manifest[key] != original[key] else { continue }
      let root = try members(at: "")
      let property = root.first(where: { $0.key == key })
      guard let values = manifest[key]?.objectValue else {
        removeRootMember(named: key, from: root)
        continue
      }

      let previous = original[key]?.objectValue
      let order = manifest.jsonKeys(at: "/" + key)
      if let property, previous != nil {
        if sortPackages && values.contains(where: { previous?[$0.key] != $0.value }) {
          replace(property.value, with: requirementObject(values, orderedBy: order))
        } else {
          try updateRequirements(at: "/" + key, old: previous ?? [:], new: values)
        }
      } else {
        let pair = ComposerJSONWriter.encodeString(key) + ": " + requirementObject(values, orderedBy: order)
        if let property {
          replace(property.start..<property.value.upperBound, with: pair)
        } else {
          let closingBrace = contents.count - 1
          if let last = root.last {
            replace(last.value.upperBound..<closingBrace, with: "," + newline + indentation + pair + newline)
          } else {
            replace(closingBrace..<closingBrace, with: indentation + pair + newline)
          }
        }
      }
    }
  }

  private mutating func updateRequirements(
    at path: String, old: [String: JSONValue], new: [String: JSONValue]
  ) throws {
    for name in old.keys.sorted() where new[name] == nil {
      let entries = try members(at: path)
      guard let index = entries.firstIndex(where: { $0.key == name }) else { continue }
      let entry = entries[index]
      if index > 0 {
        let previousEnd = entries[index - 1].value.upperBound
        let comma = contents[previousEnd..<entry.start].firstIndex(of: 0x2C) ?? previousEnd
        replace(comma..<entry.value.upperBound, with: "")
      } else if entries.count > 1 {
        replace(entry.start..<entries[1].start, with: "")
      }
    }
    for name in new.keys.sorted() where new[name] != old[name] {
      guard let version = new[name]?.stringValue else { continue }
      let entries = try members(at: path)
      let encodedName = ComposerJSONWriter.encodeString(name)
      let encodedVersion = ComposerJSONWriter.encodeString(version)
      if let entry = entries.first(where: { $0.key == name }) {
        let separator = String(decoding: contents[entry.keyRange.upperBound..<entry.value.lowerBound], as: UTF8.self)
        replace(entry.start..<entry.value.upperBound, with: encodedName + separator + encodedVersion)
      } else if let last = entries.last {
        let offset = last.value.upperBound
        replace(offset..<offset, with: "," + newline + indentation + indentation + encodedName + ": " + encodedVersion)
      } else if let property = try members(at: "").first(where: { "/" + $0.key == path }) {
        replace(property.value, with: requirementObject(new, orderedBy: [name]))
      }
    }
  }

  private mutating func removeRootMember(named key: String, from root: [Member]) {
    guard let index = root.firstIndex(where: { $0.key == key }) else { return }
    let member = root[index]
    if index + 1 < root.count {
      replace(member.start..<root[index + 1].start, with: "")
    } else if index > 0 {
      let previousEnd = root[index - 1].value.upperBound
      let closingBrace = contents.count - 1
      let gap = String(decoding: contents[previousEnd..<member.start], as: UTF8.self)
      let retainedWhitespace = gap.replacingOccurrences(of: ",", with: "")
        .replacingOccurrences(of: #"[ \t]+$"#, with: "", options: .regularExpression)
      replace(previousEnd..<closingBrace, with: retainedWhitespace)
    } else {
      contents = Data("{\n}".utf8)
    }
  }

  private func requirementObject(_ values: [String: JSONValue], orderedBy order: [String]) -> String {
    let keys = order + values.keys.filter { !order.contains($0) }.sorted()
    let pairs = keys.map { key in
      let value = values[key]?.stringValue.map(ComposerJSONWriter.encodeString) ?? "null"
      return indentation + indentation + ComposerJSONWriter.encodeString(key) + ": " + value
    }
    return "{" + newline + pairs.joined(separator: "," + newline) + newline + indentation + "}"
  }

  private func members(at path: String) throws -> [Member] {
    try JSONKeyOrderParser.objectMembers(contents)[path] ?? []
  }

  private mutating func replace(_ range: Range<Int>, with text: String) {
    contents.replaceSubrange(range, with: text.utf8)
  }
}
