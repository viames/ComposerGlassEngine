import Foundation
import Testing

@testable import ComposerGlassEngine

@Suite("Composer native inspector")
struct ComposerNativeInspectorTests {
  @Test("Validate separates publish errors, lock errors, and general warnings")
  func validatesProjectSemantics() async throws {
    let project = try temporaryDirectory(prefix: "ComposerNativeInspectorTests")
    defer { try? FileManager.default.removeItem(at: project) }
    let manifestData = Data(
      #"{"require":{"vendor/plugin":"^1.0"},"require-dev":{"vendor/plugin":"^1.0"}}"#.utf8
    )
    try manifestData.write(to: project.appendingPathComponent("composer.json"))
    let plugin = try ComposerLockedPackage(
      name: "vendor/plugin",
      version: "1.0.0",
      fields: ["type": .string("composer-plugin")]
    )
    let lock = try ComposerLockFile(
      contentHash: String(repeating: "0", count: 32),
      packages: [plugin]
    )
    try lock.encoded().write(to: project.appendingPathComponent("composer.lock"))
    let inspector = ComposerNativeInspector(source: InspectorStubSource(packages: [:]))

    let result = try await inspector.validate(projectDirectoryURL: project)

    #expect(result.errors.map(\.code).contains(.lockFileStale))
    #expect(result.publishErrors.map(\.code).contains(.missingPackageName))
    #expect(result.publishErrors.map(\.code).contains(.missingDescription))
    #expect(result.warnings.map(\.code).contains(.duplicateRuntimeAndDevelopmentRequirement))
    #expect(result.warnings.map(\.code).contains(.missingLicense))
  }

  @Test("Show identifies direct, transitive, runtime, and development packages")
  func showsLockedPackages() async throws {
    let project = try temporaryDirectory(prefix: "ComposerNativeInspectorTests")
    defer { try? FileManager.default.removeItem(at: project) }
    let manifestData = Data(
      #"{"require":{"vendor/app":"^1.0"},"require-dev":{"vendor/tool":"^2.0"}}"#.utf8
    )
    try manifestData.write(to: project.appendingPathComponent("composer.json"))
    try writeInstalled(
      """
      {"packages":[{"name":"vendor/app","version":"1.0.0"},
        {"name":"vendor/transitive","version":"1.1.0"},
        {"name":"vendor/tool","version":"2.0.0"}],"dev-package-names":["vendor/tool"]}
      """,
      in: project
    )
    let inspector = ComposerNativeInspector(source: InspectorStubSource(packages: [:]))

    let packages = try await inspector.show(projectDirectoryURL: project)

    #expect(packages.map(\.name) == ["vendor/app", "vendor/tool", "vendor/transitive"])
    #expect(packages.first(where: { $0.name == "vendor/app" })?.directRequirement == true)
    #expect(packages.first(where: { $0.name == "vendor/transitive" })?.directRequirement == false)
    #expect(packages.first(where: { $0.name == "vendor/tool" })?.isDevelopment == true)
  }

  @Test("Outdated distinguishes the latest release from the latest root-compatible release")
  func findsOutdatedPackages() async throws {
    let project = try temporaryDirectory(prefix: "ComposerNativeInspectorTests")
    defer { try? FileManager.default.removeItem(at: project) }
    let manifestData = Data(#"{"require":{"vendor/app":"^1.0"}}"#.utf8)
    try manifestData.write(to: project.appendingPathComponent("composer.json"))
    try writeInstalled(#"[{"name":"vendor/app","version":"1.0.0"}]"#, in: project)
    let source = InspectorStubSource(packages: [
      "vendor/app": [
        try ComposerRepositoryPackage(name: "vendor/app", version: "1.0.0"),
        try ComposerRepositoryPackage(name: "vendor/app", version: "1.8.0"),
        try ComposerRepositoryPackage(name: "vendor/app", version: "2.0.0"),
        try ComposerRepositoryPackage(
          name: "vendor/app", version: "3.0.0", requirements: ["php": "^9.0"]
        ),
        try ComposerRepositoryPackage(name: "vendor/app", version: "4.0.0-beta"),
      ]
    ])

    let outdated = try await ComposerNativeInspector(source: source).outdated(
      projectDirectoryURL: project,
      platform: ComposerResolutionPlatform(packages: ["php": "8.5.12"])
    )

    #expect(outdated.first?.latestVersion == "2.0.0")
    #expect(outdated.first?.latestCompatibleVersion == "1.8.0")
  }

  private func writeInstalled(_ json: String, in project: URL) throws {
    let metadataDirectory = project.appendingPathComponent("vendor/composer", isDirectory: true)
    try FileManager.default.createDirectory(at: metadataDirectory, withIntermediateDirectories: true)
    try Data(json.utf8).write(to: metadataDirectory.appendingPathComponent("installed.json"))
    let installed = try ComposerInstalledRepository.read(in: project, manifest: ComposerManifest())
    for package in installed.packages {
      try FileManager.default.createDirectory(
        at: project.appendingPathComponent("vendor").appendingPathComponent(package.name),
        withIntermediateDirectories: true
      )
    }
  }
}

private actor InspectorStubSource: ComposerPackageSource {
  let stored: [String: [ComposerRepositoryPackage]]

  init(packages: [String: [ComposerRepositoryPackage]]) {
    stored = packages
  }

  func packages(
    named packageName: String,
    includeDevelopmentVersions: Bool
  ) async throws -> [ComposerRepositoryPackage] {
    stored[packageName] ?? []
  }
}

private func temporaryDirectory(prefix: String) throws -> URL {
  let url = FileManager.default.temporaryDirectory
    .appendingPathComponent(prefix + "-" + UUID().uuidString)
  try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
  return url
}
