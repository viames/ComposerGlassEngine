import Foundation
import Testing

@testable import ComposerGlassEngine

@Suite("Composer native dependency manager")
struct ComposerNativeDependencyManagerTests {
  @Test("Require resolves, writes, installs, and rolls back every project artifact")
  func requiresAndRollsBackPackage() async throws {
    let projectURL = try temporaryDirectory()
    defer { removeNativeTestArtifacts(for: projectURL) }
    let originalManifest = Data(#"{"name":"example/project"}"#.utf8)
    try originalManifest.write(to: projectURL.appendingPathComponent("composer.json"))
    let source = DependencyStubSource(packages: [
      "vendor/library": [try metapackage("vendor/library", "1.4.2")]
    ])
    let manager = try makeManager(source: source, projectURL: projectURL)

    let result = try await manager.perform(
      .require(package: "vendor/library", constraint: nil, development: false),
      in: projectURL
    )
    let manifest = try ComposerManifest.decode(
      from: Data(contentsOf: projectURL.appendingPathComponent("composer.json"))
    )
    let lock = try ComposerLockFile.decode(
      from: Data(contentsOf: projectURL.appendingPathComponent("composer.lock"))
    )

    #expect(try manifest.requirements()["vendor/library"] == "^1.4")
    #expect(try lock.packages().map(\.name) == ["vendor/library"])
    #expect(
      FileManager.default.fileExists(atPath: projectURL.appendingPathComponent("vendor").path))
    let mutation = try #require(result.mutation)
    #expect(
      try await manager.completedMutations(in: projectURL).map(\.identifier) == [
        mutation.identifier
      ])

    try await manager.rollback(mutation)

    #expect(
      try Data(contentsOf: projectURL.appendingPathComponent("composer.json")) == originalManifest)
    #expect(
      !FileManager.default.fileExists(
        atPath: projectURL.appendingPathComponent("composer.lock").path))
    #expect(
      !FileManager.default.fileExists(atPath: projectURL.appendingPathComponent("vendor").path))

  }

  @Test("Remove updates the manifest and can restore the preceding installed state")
  func removesAndRestoresPackage() async throws {
    let projectURL = try temporaryDirectory()
    defer { removeNativeTestArtifacts(for: projectURL) }
    try Data(#"{"require":{"vendor/library":"^1.0"}}"#.utf8).write(
      to: projectURL.appendingPathComponent("composer.json")
    )
    let source = DependencyStubSource(packages: [
      "vendor/library": [try metapackage("vendor/library", "1.2.0")]
    ])
    let manager = try makeManager(source: source, projectURL: projectURL)
    _ = try await manager.perform(.updateAll, in: projectURL)
    let installedManifest = try Data(contentsOf: projectURL.appendingPathComponent("composer.json"))
    let installedLock = try Data(contentsOf: projectURL.appendingPathComponent("composer.lock"))

    let removal = try await manager.perform(.remove(package: "vendor/library"), in: projectURL)
    let removedManifest = try ComposerManifest.decode(
      from: Data(contentsOf: projectURL.appendingPathComponent("composer.json"))
    )
    #expect(try removedManifest.requirements().isEmpty)
    #expect(try removal.lockFile.packages().isEmpty)

    try await manager.rollback(try #require(removal.mutation))

    #expect(
      try Data(contentsOf: projectURL.appendingPathComponent("composer.json")) == installedManifest)
    #expect(
      try Data(contentsOf: projectURL.appendingPathComponent("composer.lock")) == installedLock)
  }

  @Test("Require and remove preserve tabs, CRLF and unrelated manifest bytes")
  func preservesManifestLayoutAcrossDependencyEdits() async throws {
    let projectURL = try temporaryDirectory()
    defer { removeNativeTestArtifacts(for: projectURL) }
    let manifestURL = projectURL.appendingPathComponent("composer.json")
    let original = Data(([
      "{", "\t\"name\": \"example/project\",", "\t\"require\": {",
      "\t\t\"vendor/first\":\"^1\"", "\t},", "\t\"keywords\": [\"one\", \"two\"]", "}", "",
    ].joined(separator: "\r\n")).utf8)
    try original.write(to: manifestURL)
    let source = DependencyStubSource(packages: [
      "vendor/first": [try metapackage("vendor/first", "1.1.0")],
      "vendor/second": [try metapackage("vendor/second", "1.2.0")],
    ])
    let manager = try makeManager(source: source, projectURL: projectURL)

    let addition = try await manager.perform(
      .require(package: "vendor/second", constraint: "^1", development: false), in: projectURL)
    let expected = String(decoding: original, as: UTF8.self).replacingOccurrences(
      of: "\"vendor/first\":\"^1\"", with: "\"vendor/first\":\"^1\",\r\n\t\t\"vendor/second\": \"^1\"")
    #expect(try Data(contentsOf: manifestURL) == Data(expected.utf8))

    let removal = try await manager.perform(.remove(package: "vendor/second"), in: projectURL)
    #expect(try Data(contentsOf: manifestURL) == original)
    try await manager.rollback(try #require(removal.mutation))
    #expect(try Data(contentsOf: manifestURL) == Data(expected.utf8))
    try await manager.rollback(try #require(addition.mutation))
    #expect(try Data(contentsOf: manifestURL) == original)
  }

  @Test("An incomplete backup or a vendor conflict leaves all current project files in place")
  func rejectsIncompleteBackupAndVendorConflict() async throws {
    let projectURL = try temporaryDirectory()
    defer { removeNativeTestArtifacts(for: projectURL) }
    let manifestURL = projectURL.appendingPathComponent("composer.json")
    let lockURL = projectURL.appendingPathComponent("composer.lock")
    try Data(#"{"require":{"vendor/library":"^1.0"}}"#.utf8).write(to: manifestURL)
    let source = DependencyStubSource(packages: [
      "vendor/library": [try metapackage("vendor/library", "1.2.0")]
    ])
    let manager = try makeManager(source: source, projectURL: projectURL)
    _ = try await manager.perform(.updateAll, in: projectURL)
    let removal = try await manager.perform(.remove(package: "vendor/library"), in: projectURL)
    let mutation = try #require(removal.mutation)
    let installedManifest = try Data(contentsOf: manifestURL)
    let installedLock = try Data(contentsOf: lockURL)
    let installedAutoload = projectURL.appendingPathComponent("vendor/autoload.php")
    let autoload = try Data(contentsOf: installedAutoload)
    let lockBackupURL = mutation.backupDirectoryURL.appendingPathComponent("composer.lock")
    let lockBackup = try Data(contentsOf: lockBackupURL)
    try FileManager.default.removeItem(at: lockBackupURL)

    await #expect(throws: CocoaError.self) { try await manager.rollback(mutation) }
    #expect(try Data(contentsOf: manifestURL) == installedManifest)
    #expect(try Data(contentsOf: lockURL) == installedLock)
    #expect(try Data(contentsOf: installedAutoload) == autoload)

    try lockBackup.write(to: lockBackupURL)
    let modifiedAutoload = autoload + Data("\n// Changed by the project\n".utf8)
    try modifiedAutoload.write(to: installedAutoload)
    await #expect(throws: ComposerVendorTransactionError.self) { try await manager.rollback(mutation) }
    #expect(try Data(contentsOf: manifestURL) == installedManifest)
    #expect(try Data(contentsOf: lockURL) == installedLock)
    #expect(try Data(contentsOf: installedAutoload) == modifiedAutoload)

    try autoload.write(to: installedAutoload)
    try await manager.rollback(mutation)
    #expect(try Data(contentsOf: lockURL) == lockBackup)
  }

  @Test("A selective dry run keeps unrelated locked root packages pinned")
  func selectivelyUpdatesOnePackage() async throws {
    let projectURL = try temporaryDirectory()
    defer { removeNativeTestArtifacts(for: projectURL) }
    let manifestData = Data(
      #"{"require":{"vendor/a":"^1.0 || ^2.0","vendor/b":"^1.0 || ^2.0"}}"#.utf8
    )
    try manifestData.write(to: projectURL.appendingPathComponent("composer.json"))
    let oldA = try ComposerLockedPackage(
      name: "vendor/a",
      version: "1.0.0",
      fields: try metapackage("vendor/a", "1.0.0").fields
    )
    let oldB = try ComposerLockedPackage(
      name: "vendor/b",
      version: "1.0.0",
      fields: try metapackage("vendor/b", "1.0.0").fields
    )
    let lock = try ComposerLockFile(
      contentHash: ComposerContentHash.compute(from: manifestData),
      packages: [oldA, oldB]
    )
    try lock.encoded().write(to: projectURL.appendingPathComponent("composer.lock"))
    let source = DependencyStubSource(packages: [
      "vendor/a": [try metapackage("vendor/a", "1.0.0"), try metapackage("vendor/a", "2.0.0")],
      "vendor/b": [try metapackage("vendor/b", "1.0.0"), try metapackage("vendor/b", "2.0.0")],
    ])
    let manager = try makeManager(source: source, projectURL: projectURL)

    let result = try await manager.perform(
      .updateSelected(packages: ["vendor/a"], withDependencies: false),
      in: projectURL,
      dryRun: true
    )

    #expect(
      try result.lockFile.packages().map { $0.name + "@" + $0.version } == [
        "vendor/a@2.0.0", "vendor/b@1.0.0",
      ])
    let glob = try await manager.perform(
      .updateSelected(packages: ["VENDOR/*", "vendor/absent"], withDependencies: false),
      in: projectURL, dryRun: true
    )
    #expect(try glob.lockFile.packages().map(\.version) == ["2.0.0", "2.0.0"])
    let unmatched = try await manager.perform(
      .updateSelected(packages: ["vendor/absent"], withDependencies: false),
      in: projectURL, dryRun: true
    )
    #expect(try unmatched.lockFile.packages().map(\.version) == ["1.0.0", "1.0.0"])
    #expect(
      try Data(contentsOf: projectURL.appendingPathComponent("composer.json")) == manifestData)
    #expect(
      !FileManager.default.fileExists(atPath: projectURL.appendingPathComponent("vendor").path))
  }

  @Test("Require preserves locked transitive versions and recommends a full 0.x constraint")
  func requiresWithLockedTransitiveDependency() async throws {
    let projectURL = try temporaryDirectory()
    defer { removeNativeTestArtifacts(for: projectURL) }
    let manifest = Data(#"{"require":{"vendor/root":"^1"}}"#.utf8)
    try manifest.write(to: projectURL.appendingPathComponent("composer.json"))
    let root = try metapackage("vendor/root", "1.0.0", requirements: ["vendor/shared": "*"])
    let old = try metapackage("vendor/shared", "1.0.0")
    let lock = try ComposerLockFile(
      contentHash: ComposerContentHash.compute(from: manifest),
      packages: [root, old].map { try ComposerLockedPackage(name: $0.name, version: $0.version, fields: $0.fields) }
    )
    try lock.encoded().write(to: projectURL.appendingPathComponent("composer.lock"))
    let manager = try makeManager(source: DependencyStubSource(packages: [
      "vendor/root": [root],
      "vendor/shared": [old, try metapackage("vendor/shared", "2.0.0")],
      "vendor/new": [try metapackage("vendor/new", "0.4.2", requirements: ["vendor/shared": "*"])],
    ]), projectURL: projectURL)

    let result = try await manager.perform(.require(package: "vendor/new", constraint: nil, development: false), in: projectURL)
    #expect(try result.manifest.requirements()["vendor/new"] == "^0.4.2")
    #expect(try result.lockFile.packages().first { $0.name == "vendor/shared" }?.version == "1.0.0")
  }

  @Test("Remove keeps a transitive package, reports exit 2, and preserves rollback")
  func reportsRetainedTransitiveRemoval() async throws {
    let projectURL = try temporaryDirectory()
    defer { removeNativeTestArtifacts(for: projectURL) }
    let manifest = Data(#"{"require":{"vendor/root":"^1","vendor/shared":"^1"}}"#.utf8)
    try manifest.write(to: projectURL.appendingPathComponent("composer.json"))
    let manager = try makeManager(source: DependencyStubSource(packages: [
      "vendor/root": [try metapackage("vendor/root", "1.0.0", requirements: ["vendor/shared": "^1"])],
      "vendor/shared": [try metapackage("vendor/shared", "1.0.0")],
    ]), projectURL: projectURL)
    _ = try await manager.perform(.updateAll, in: projectURL)

    let removal = try await manager.perform(.remove(package: "vendor/shared"), in: projectURL)
    #expect(removal.exitCode == 2)
    #expect(removal.retainedRemoval == "vendor/shared")
    #expect(try removal.manifest.requirements()["vendor/shared"] == nil)
    #expect(try removal.lockFile.packages().contains { $0.name == "vendor/shared" })
    try await manager.rollback(try #require(removal.mutation))
    #expect(try Data(contentsOf: projectURL.appendingPathComponent("composer.json")) == manifest)
  }

  @Test("Removing an absent package succeeds without changing manifest requirements")
  func removesAbsentPackage() async throws {
    let projectURL = try temporaryDirectory()
    defer { removeNativeTestArtifacts(for: projectURL) }
    let manifestData = Data(#"{"name":"example/project"}"#.utf8)
    try manifestData.write(to: projectURL.appendingPathComponent("composer.json"))
    let manager = try makeManager(
      source: DependencyStubSource(packages: [:]), projectURL: projectURL)

    let removal = try await manager.perform(.remove(package: "vendor/missing"), in: projectURL)
    #expect(removal.exitCode == 0)

    #expect(
      try Data(contentsOf: projectURL.appendingPathComponent("composer.json")) == manifestData)
  }

  @Test("Recovery restores project files when interruption precedes vendor activation")
  func recoversBeforeVendorActivation() async throws {
    let projectURL = try temporaryDirectory()
    defer { removeNativeTestArtifacts(for: projectURL) }
    let manifestData = Data(#"{"require":{"vendor/library":"^1.0"}}"#.utf8)
    try manifestData.write(to: projectURL.appendingPathComponent("composer.json"))
    let source = DependencyStubSource(packages: [
      "vendor/library": [try metapackage("vendor/library", "1.0.0")]
    ])
    let interrupted = try makeManager(
      source: source,
      projectURL: projectURL,
      interruptionPoint: .afterProjectFilesWritten
    )

    await #expect(throws: ComposerNativeDependencyManagerTestError.simulatedInterruption) {
      try await interrupted.perform(.updateAll, in: projectURL)
    }
    let recovery = try makeManager(source: source, projectURL: projectURL)

    let recovered = try await recovery.recoverInterruptedMutation(in: projectURL)

    #expect(recovered == nil)
    #expect(
      try Data(contentsOf: projectURL.appendingPathComponent("composer.json")) == manifestData)
    #expect(
      !FileManager.default.fileExists(
        atPath: projectURL.appendingPathComponent("composer.lock").path
      ))
  }

  @Test("Recovery commits project files when vendor activation had completed")
  func recoversAfterVendorActivation() async throws {
    let projectURL = try temporaryDirectory()
    defer { removeNativeTestArtifacts(for: projectURL) }
    try Data(#"{"require":{"vendor/library":"^1.0"}}"#.utf8).write(
      to: projectURL.appendingPathComponent("composer.json")
    )
    let source = DependencyStubSource(packages: [
      "vendor/library": [try metapackage("vendor/library", "1.0.0")]
    ])
    let interrupted = try makeManager(
      source: source,
      projectURL: projectURL,
      interruptionPoint: .afterVendorInstalled
    )

    await #expect(throws: ComposerNativeDependencyManagerTestError.simulatedInterruption) {
      try await interrupted.perform(.updateAll, in: projectURL)
    }
    let recovery = try makeManager(source: source, projectURL: projectURL)

    let recovered = try #require(
      try await recovery.recoverInterruptedMutation(in: projectURL)
    )

    #expect(
      FileManager.default.fileExists(
        atPath: projectURL.appendingPathComponent("composer.lock").path
      ))
    #expect(
      FileManager.default.fileExists(atPath: projectURL.appendingPathComponent("vendor").path))
    #expect(
      try await recovery.completedMutations(in: projectURL).first?.identifier
        == recovered.identifier)
  }

  private func makeManager(
    source: DependencyStubSource,
    projectURL: URL,
    interruptionPoint: ComposerNativeDependencyManagerInterruptionPoint? = nil
  ) throws -> ComposerNativeDependencyManager {
    let cacheURL = projectURL.appendingPathComponent("cache", isDirectory: true)
    let stateStorage = nativeTestStateStorage(for: projectURL)
    let installer = ComposerNativeInstaller(
      downloader: try ComposerPackageDownloader(cacheDirectory: cacheURL),
      stateStorage: stateStorage
    )
    return ComposerNativeDependencyManager(
      source: source,
      installer: installer,
      stateStorage: stateStorage,
      interruptionPoint: interruptionPoint
    )
  }

  private func metapackage(_ name: String, _ version: String, requirements: [String: String] = [:]) throws
    -> ComposerRepositoryPackage
  {
    try ComposerRepositoryPackage(
      name: name,
      version: version,
      requirements: requirements,
      additionalFields: ["type": .string("metapackage")]
    )
  }

  private func temporaryDirectory() throws -> URL {
    let url = FileManager.default.temporaryDirectory
      .appendingPathComponent("ComposerNativeDependencyManagerTests-" + UUID().uuidString)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
  }
}

private actor DependencyStubSource: ComposerPackageSource {
  let storedPackages: [String: [ComposerRepositoryPackage]]

  init(packages: [String: [ComposerRepositoryPackage]]) {
    self.storedPackages = packages
  }

  func packages(
    named packageName: String,
    includeDevelopmentVersions: Bool
  ) async throws -> [ComposerRepositoryPackage] {
    storedPackages[packageName] ?? []
  }
}
