import Foundation
import Testing

@testable import ComposerGlassEngine

@Suite("Composer 2.11.3 dependency policies")
struct ComposerProjectPolicyTests {
  @Test("Resolution excludes blocked versions before choosing a candidate")
  func blocksMatchingAdvisories() async throws {
    let root = try project(#"{"require":{"vendor/example":"^1"}}"#)
    defer { try? FileManager.default.removeItem(at: root.deletingLastPathComponent()) }
    let repository = try ComposerRepositoryClient(repositoryURL: URL(string: "https://example.test")!,
      transport: PolicyTransport(), metadataCacheValidityInterval: 300)
    let storage = ComposerNativeStateStorage(rootDirectoryURL: root.deletingLastPathComponent().appendingPathComponent("state"))
    let installer = try ComposerNativeInstaller(cacheDirectoryURL: root.appendingPathComponent("cache"), stateStorage: storage)
    let manager = ComposerNativeDependencyManager(source: repository, installer: installer, stateStorage: storage)

    let selected = try await manager.perform(.updateAll, in: root, dryRun: true)
    #expect(try selected.lockFile.packages().map(\.version) == ["1.0.0"])
    let exact = root.appendingPathComponent("composer.json")
    try Data(#"{"require":{"vendor/example":"1.1.0"}}"#.utf8).write(to: exact)
    do {
      _ = try await manager.perform(.updateAll, in: root, dryRun: true)
      Issue.record("A blocked candidate was selected")
    } catch let ComposerDependencyResolverError.resolutionFailed(problem) {
      #expect(problem.reason == .blockedByPolicy("advisories"))
    }

    try Data(
      #"{"require":{"vendor/example":"^1"},"config":{"policy":{"malware":false,"advisories":{"ignore-id":{"PKSA-example":{"on-block":true,"on-audit":false}}}}}}"#.utf8
    ).write(to: exact)
    let withException = try await manager.perform(.updateAll, in: root, dryRun: true)
    #expect(try withException.lockFile.packages().map(\.version) == ["1.1.0"])
  }

  @Test("Explicit audit distinguishes ignored advisories, abandonment and filter lists")
  func auditsPolicyFindings() async throws {
    let root = try project(
      #"{"require":{"vendor/example":"^1"},"config":{"policy":{"advisories":{"ignore-severity":["medium"]},"abandoned":{"audit":"report"},"malware":{"audit":"fail"}}}}"#
    )
    defer { try? FileManager.default.removeItem(at: root.deletingLastPathComponent()) }
    let reference = try ComposerLockFile(
      contentHash: ComposerContentHash.compute(from: Data(contentsOf: root.appendingPathComponent("composer.json"))),
      packages: [ComposerLockedPackage(name: "vendor/example", version: "1.1.0", fields: [
        "abandoned": .string("vendor/replacement"),
      ])]
    )
    try reference.encoded().write(to: root.appendingPathComponent("composer.lock"))
    let transport = PolicyTransport()
    let repository = try ComposerRepositoryClient(repositoryURL: URL(string: "https://example.test")!, transport: transport)
    let client = try ComposerSecurityAdvisoryClient(transport: transport, policyRepository: repository)
    let result = try await client.auditInstalled(projectDirectoryURL: root, locked: true)

    #expect(result.advisories.isEmpty)
    #expect(result.ignoredAdvisories.map(\.advisoryID) == ["PKSA-example"])
    #expect(result.ignoredAdvisories.first?.ignoreReason == "medium severity is ignored")
    #expect(Set(result.findings.map(\.policy)) == ["abandoned", "malware"])
    #expect(result.exitCode == 1)
    let json = try #require(ComposerNativeAuditOutput.json(result))
    let output = try JSONDecoder().decode(JSONValue.self, from: json).objectValue
    #expect(output?["abandoned"]?.objectValue?["vendor/example"] == .string("vendor/replacement"))
    #expect(output?["filter"]?.objectValue?["vendor/example"]?.arrayValue?.first?.objectValue?["id"] == .string("fixture-policy"))

    let storage = ComposerNativeStateStorage(rootDirectoryURL: root.deletingLastPathComponent().appendingPathComponent("state"))
    let installer = try ComposerNativeInstaller(
      cacheDirectoryURL: root.appendingPathComponent("cache"), stateStorage: storage, policyRepository: repository
    )
    await #expect(throws: ComposerPolicyError.blockedPackage(name: "vendor/example", version: "1.1.0", policy: "malware")) {
      try await installer.install(projectDirectoryURL: root)
    }
    #expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent("vendor").path))
  }

  @Test("Cooldown uses publication time and separates blocking and audit exceptions")
  func evaluatesCooldownScopes() throws {
    let manifest = try ComposerManifest.decode(from: Data(
      #"{"config":{"policy":{"cooldown":{"period":"7 days","audit":"report","ignore":{"vendor/*":{"constraint":"^1","on-audit":false}}}}}}"#.utf8
    ))
    let now = try #require(ISO8601DateFormatter().date(from: "2026-11-27T12:00:00Z"))
    let update = try #require(try ComposerCooldownPolicy(manifest: manifest, now: now))
    let audit = try #require(try ComposerCooldownPolicy(manifest: manifest, scope: .audit, now: now))
    let package = try ComposerLockedPackage(name: "vendor/example", version: "1.1.0", fields: [
      "time": .string("2025-10-19T12:00:00Z"),
      "published-time": .string("2026-11-25T12:00:00Z"),
    ])
    #expect(!update.withholds(package))
    #expect(audit.withholds(package))
    #expect(audit.auditInformation(for: package)?.availableIn == "5 days")
  }

  @Test("A runtime audit follows virtual providers and excludes development-only packages")
  func followsProductionAuditGraph() async throws {
    let root = try project(
      #"{"require":{"vendor/virtual":"^1"},"require-dev":{"vendor/example":"^1"},"config":{"policy":{"malware":false}}}"#
    )
    defer { try? FileManager.default.removeItem(at: root.deletingLastPathComponent()) }
    let directory = root.appendingPathComponent("vendor/composer")
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    try Data(#"""
      {"packages":[
        {"name":"vendor/provider","version":"1.0.0","type":"metapackage","provide":{"vendor/virtual":"^1"},"require":{"vendor/example":"^1"}},
        {"name":"vendor/example","version":"1.1.0","type":"metapackage"},
        {"name":"vendor/dev","version":"1.0.0","type":"metapackage"}],
       "dev-package-names":["vendor/example","vendor/dev"]}
      """#.utf8).write(to: directory.appendingPathComponent("installed.json"))
    let client = try ComposerSecurityAdvisoryClient(transport: PolicyTransport())
    let runtime = try await client.auditInstalled(projectDirectoryURL: root, includeDevelopmentPackages: false)
    #expect(runtime.advisories.map(\.packageName) == ["vendor/example"])
    let direct = try await client.auditInstalled(
      projectDirectoryURL: root, includeDevelopmentPackages: false, directOnly: true
    )
    #expect(direct.status == .completed)
    #expect(direct.advisories.isEmpty)
    #expect(direct.exitCode == 0)
  }

  private func project(_ json: String) throws -> URL {
    let root = FileManager.default.temporaryDirectory
      .appendingPathComponent("ComposerPolicy-" + UUID().uuidString)
      .appendingPathComponent("project")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    try Data(json.utf8).write(to: root.appendingPathComponent("composer.json"))
    return root
  }
}

private struct PolicyTransport: ComposerRepositoryTransport {
  func response(for request: URLRequest) async throws -> ComposerHTTPResponse {
    let url = try #require(request.url)
    let json: String
    switch url.path {
    case "/packages.json":
      json = #"{"packages":{},"metadata-url":"/p2/%package%.json","security-advisories":{"metadata":true},"filter":{"metadata":true,"lists":{"malware":{"enabled":true}}}}"#
    case "/p2/vendor/example.json":
      json = """
        {"packages":{"vendor/example":[{"name":"vendor/example","version":"1.0.0"},
          {"name":"vendor/example","version":"1.1.0"}]},
          "security-advisories":[{"advisoryId":"PKSA-example","affectedVersions":"1.1.0"}],
          "filter":{"malware":[{"constraint":"1.1.0","id":"fixture-policy"}]}}
        """
    case "/api/security-advisories", "/api/security-advisories/":
      json = """
        {"advisories":{"vendor/example":[{"advisoryId":"PKSA-example",
          "packageName":"vendor/example","title":"Fixture advisory","affectedVersions":"1.1.0","severity":"medium"}]}}
        """
    default:
      return ComposerHTTPResponse(data: Data(), statusCode: 404, finalURL: url)
    }
    return ComposerHTTPResponse(data: Data(json.utf8), statusCode: 200, finalURL: url)
  }
}
