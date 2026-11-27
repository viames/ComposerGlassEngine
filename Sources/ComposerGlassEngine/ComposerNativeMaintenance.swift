import Foundation

public enum ComposerNativeMaintenanceError: Error, Equatable, Sendable {
  case projectDirectoryMissing(URL)
  case composerManifestMissing(URL)
  case vendorDirectoryMissing(URL)
  case symbolicLink(URL)
  case strictPSRRequiresOptimization
}

public enum ComposerNativeMaintenanceEvent: Equatable, Sendable {
  case preparingVendor
  case missingDependencies
  case generatingAutoload(optimized: Bool, authoritative: Bool)
  case activatingVendor
  case completed
}

public struct ComposerNativeMaintenanceResult: Equatable, Sendable {
  public let transaction: ComposerVendorTransactionResult
  public let autoload: ComposerAutoloadGenerationResult
  public let binaries: [ComposerGeneratedBinary]
  public let missingDependencies: Bool
  public let exitCode: Int32

  public init(
    transaction: ComposerVendorTransactionResult,
    autoload: ComposerAutoloadGenerationResult,
    binaries: [ComposerGeneratedBinary],
    missingDependencies: Bool = false,
    exitCode: Int32 = 0
  ) {
    self.transaction = transaction
    self.autoload = autoload
    self.binaries = binaries
    self.missingDependencies = missingDependencies
    self.exitCode = exitCode
  }
}

/// Rebuilds generated vendor metadata on a private copy and activates it with
/// the same crash-recoverable transaction used by native installation.
public actor ComposerNativeMaintenance {
  private let transaction: ComposerVendorTransaction
  private let autoloadGenerator = ComposerAutoloadGenerator()
  private let fileManager = FileManager()
  private let stateStorage: ComposerNativeStateStorage

  public init(
    stateStorage: ComposerNativeStateStorage = .applicationSupport
  ) {
    self.transaction = ComposerVendorTransaction(stateStorage: stateStorage)
    self.stateStorage = stateStorage
  }

  public func dumpAutoload(
    projectDirectoryURL: URL,
    includeDevelopmentAutoload: Bool? = nil,
    optimize: Bool = false,
    authoritative: Bool = false,
    strictPSR: Bool = false,
    progress: (@Sendable (ComposerNativeMaintenanceEvent) async -> Void)? = nil
  ) async throws -> ComposerNativeMaintenanceResult {
    let projectURL = projectDirectoryURL.resolvingSymlinksInPath().standardizedFileURL
    let manifestURL = projectURL.appendingPathComponent("composer.json")
    let vendorURL = projectURL.appendingPathComponent("vendor", isDirectory: true)
    try validateDirectory(
      projectURL,
      missing: .projectDirectoryMissing(projectURL)
    )
    guard fileManager.fileExists(atPath: manifestURL.path) else {
      throw ComposerNativeMaintenanceError.composerManifestMissing(manifestURL)
    }
    let manifest = try ComposerManifest.decode(from: Data(contentsOf: manifestURL))
    let config = manifest["config"]?.objectValue
    let authoritative = authoritative || config?["classmap-authoritative"]?.boolValue == true
    let optimize = optimize || authoritative || config?["optimize-autoloader"]?.boolValue == true
    let strictPSR = strictPSR || config?["strict-psr-autoloader"]?.boolValue == true
    if strictPSR && !optimize {
      throw ComposerNativeMaintenanceError.strictPSRRequiresOptimization
    }
    _ = try await transaction.recoverInterruptedTransaction(in: projectURL)
    try Task.checkCancellation()
    let hasVendor = fileManager.fileExists(atPath: vendorURL.path)
    if hasVendor {
      try validateDirectory(vendorURL, missing: .vendorDirectoryMissing(vendorURL))
      try rejectSymbolicLinks(in: vendorURL)
    }
    let installed = try ComposerInstalledRepository.read(in: projectURL, manifest: manifest, onlyReadablePackages: true)
    let includeDev = includeDevelopmentAutoload ?? installed.developmentMode
    let excluded = includeDev ? [] : installed.developmentNames
    let missingDependencies = try installed.packages.contains { package in
      guard let relative = try ComposerInstalledRepository.vendorRelativePath(for: package) else { return false }
      let path = vendorURL.appendingPathComponent(relative)
      return !fileManager.fileExists(atPath: path.path)
    }
    if missingDependencies { await progress?(.missingDependencies) }

    let stagingRoot =
      try stateStorage.stateDirectory(for: projectURL, fileManager: fileManager)
      .appendingPathComponent("staging", isDirectory: true)
      .appendingPathComponent(UUID().uuidString, isDirectory: true)
    let stagedVendor = stagingRoot.appendingPathComponent("vendor", isDirectory: true)
    try fileManager.createDirectory(at: stagingRoot, withIntermediateDirectories: true)
    var activated = false
    defer {
      if !activated {
        try? fileManager.removeItem(at: stagingRoot)
      }
    }

    await progress?(.preparingVendor)
    if hasVendor {
      try fileManager.copyItem(at: vendorURL, to: stagedVendor)
    } else {
      try fileManager.createDirectory(at: stagedVendor, withIntermediateDirectories: false)
    }
    try Task.checkCancellation()
    await progress?(.generatingAutoload(optimized: optimize, authoritative: authoritative))
    let autoload = try autoloadGenerator.generate(
      rootManifest: manifest,
      projectDirectoryURL: projectURL,
      vendorDirectoryURL: stagedVendor,
      includeDevelopmentAutoload: includeDev,
      regenerateInstalledMetadata: false,
      optimize: optimize,
      authoritative: authoritative,
      installedPlatformPackages: installed.packages.filter { !excluded.contains($0.name) },
      excludedPackageNames: excluded
    )
    try Task.checkCancellation()
    await progress?(.activatingVendor)
    let transactionResult = try await transaction.install(
      preparedVendorURL: stagedVendor,
      in: projectURL
    )
    activated = true
    try? fileManager.removeItem(at: stagingRoot)
    await progress?(.completed)
    return ComposerNativeMaintenanceResult(
      transaction: transactionResult,
      autoload: autoload,
      binaries: [],
      missingDependencies: missingDependencies,
      exitCode: missingDependencies || (strictPSR && !autoload.psrViolations.isEmpty) ? 1 : 0
    )
  }

  public func rollback(_ result: ComposerNativeMaintenanceResult) async throws {
    try await transaction.rollback(result.transaction)
  }

  private func validateDirectory(
    _ url: URL,
    missing error: ComposerNativeMaintenanceError
  ) throws {
    var isDirectory: ObjCBool = false
    guard fileManager.fileExists(atPath: url.path, isDirectory: &isDirectory), isDirectory.boolValue
    else {
      throw error
    }
    let values = try url.resourceValues(forKeys: [.isSymbolicLinkKey])
    if values.isSymbolicLink == true {
      throw ComposerNativeMaintenanceError.symbolicLink(url)
    }
  }

  private func rejectSymbolicLinks(in rootURL: URL) throws {
    guard
      let enumerator = fileManager.enumerator(
        at: rootURL,
        includingPropertiesForKeys: [.isSymbolicLinkKey],
        options: []
      )
    else {
      return
    }
    for case let url as URL in enumerator {
      if try url.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink == true {
        throw ComposerNativeMaintenanceError.symbolicLink(url)
      }
    }
  }
}
