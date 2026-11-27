import CryptoKit
import Foundation

public enum ComposerNativeDependencyError: Error, Equatable, Sendable {
  case projectDirectoryMissing(URL)
  case composerManifestMissing(URL)
  case composerLockMissing(URL)
  case invalidPackageName(String)
  case packageVersionUndetermined(String)
  case packageNotLocked(String)
  case interruptedMutationExists(URL)
  case invalidMutationJournal(URL)
  case rollbackConflict(URL)
}

public enum ComposerNativeDependencyOperation: Equatable, Sendable {
  case updateAll
  case updateSelected(packages: [String], withDependencies: Bool)
  case require(package: String, constraint: String?, development: Bool)
  case remove(package: String, development: Bool? = nil)
}

public enum ComposerNativeDependencyEvent: Equatable, Sendable {
  case recovering
  case resolving
  case resolvingPackage(name: String, candidateCount: Int)
  case tryingVersion(package: String, version: String)
  case backtracking(package: String, version: String)
  case policySourcesUnavailable
  case updateSelectionUnmatched(pattern: String, platformOnly: Bool)
  case postUpdateAudit(ComposerNativeAuditResult)
  case postUpdateAuditUnavailable
  case writingProjectFiles
  case installing(ComposerNativeInstallEvent)
  case completed
}

public struct ComposerNativeMutationResult: Equatable, Sendable {
  public let identifier: UUID
  public let projectDirectoryURL: URL
  public let backupDirectoryURL: URL
  public let vendorTransaction: ComposerVendorTransactionResult
  public let installedManifestDigest: String
  public let installedLockDigest: String

  public init(
    identifier: UUID,
    projectDirectoryURL: URL,
    backupDirectoryURL: URL,
    vendorTransaction: ComposerVendorTransactionResult,
    installedManifestDigest: String,
    installedLockDigest: String
  ) {
    self.identifier = identifier
    self.projectDirectoryURL = projectDirectoryURL
    self.backupDirectoryURL = backupDirectoryURL
    self.vendorTransaction = vendorTransaction
    self.installedManifestDigest = installedManifestDigest
    self.installedLockDigest = installedLockDigest
  }
}

public struct ComposerNativeDependencyResult: Equatable, Sendable {
  public let manifest: ComposerManifest
  public let lockFile: ComposerLockFile
  public let installResult: ComposerNativeInstallResult?
  public let mutation: ComposerNativeMutationResult?
  public let isDryRun: Bool
  public let retainedRemoval: String?

  public var exitCode: Int32 { retainedRemoval == nil ? 0 : 2 }

  public init(
    manifest: ComposerManifest,
    lockFile: ComposerLockFile,
    installResult: ComposerNativeInstallResult?,
    mutation: ComposerNativeMutationResult?,
    isDryRun: Bool,
    retainedRemoval: String? = nil
  ) {
    self.manifest = manifest
    self.lockFile = lockFile
    self.installResult = installResult
    self.mutation = mutation
    self.isDryRun = isDryRun
    self.retainedRemoval = retainedRemoval
  }
}

enum ComposerNativeDependencyManagerInterruptionPoint: Sendable {
  case afterProjectFilesWritten
  case afterVendorInstalled
}

enum ComposerNativeDependencyManagerTestError: Error {
  case simulatedInterruption
}

/// Resolves and applies dependency mutations without invoking PHP, Composer,
/// package scripts, plugins, or external executables.
public actor ComposerNativeDependencyManager {
  private enum MutationPhase: String, Codable {
    case prepared
    case filesWritten
  }

  private struct VendorRecord: Codable {
    let identifier: UUID
    let projectPath: String
    let vendorPath: String
    let backupPath: String
    let installedDigest: String
    let replacedExistingVendor: Bool

    init(_ result: ComposerVendorTransactionResult) {
      identifier = result.identifier
      projectPath = result.projectDirectoryURL.path
      vendorPath = result.vendorDirectoryURL.path
      backupPath = result.backupDirectoryURL.path
      installedDigest = result.installedDigest
      replacedExistingVendor = result.replacedExistingVendor
    }

    var result: ComposerVendorTransactionResult {
      ComposerVendorTransactionResult(
        identifier: identifier,
        projectDirectoryURL: URL(fileURLWithPath: projectPath),
        vendorDirectoryURL: URL(fileURLWithPath: vendorPath),
        backupDirectoryURL: URL(fileURLWithPath: backupPath),
        installedDigest: installedDigest,
        replacedExistingVendor: replacedExistingVendor
      )
    }
  }

  private struct MutationJournal: Codable {
    let identifier: UUID
    let projectPath: String
    let backupPath: String
    let createdAt: Date
    let manifestExisted: Bool
    let lockExisted: Bool
    let installedManifestDigest: String
    let installedLockDigest: String
    let previousVendorTransactionIdentifiers: [UUID]
    var phase: MutationPhase
    var vendor: VendorRecord?
  }

  private let source: any ComposerPackageSource
  private let platform: ComposerResolutionPlatform
  private let installer: ComposerNativeInstaller
  private let lockGenerator: ComposerLockGenerator
  private let fileManager: FileManager
  private let stateStorage: ComposerNativeStateStorage
  private let interruptionPoint: ComposerNativeDependencyManagerInterruptionPoint?

  public init(
    source: any ComposerPackageSource,
    platform: ComposerResolutionPlatform = .empty,
    installer: ComposerNativeInstaller,
    lockGenerator: ComposerLockGenerator = ComposerLockGenerator(),
    stateStorage: ComposerNativeStateStorage = .applicationSupport
  ) {
    self.source = source
    self.platform = platform
    self.installer = installer
    self.lockGenerator = lockGenerator
    self.fileManager = FileManager()
    self.stateStorage = stateStorage
    self.interruptionPoint = nil
  }

  init(
    source: any ComposerPackageSource,
    platform: ComposerResolutionPlatform = .empty,
    installer: ComposerNativeInstaller,
    lockGenerator: ComposerLockGenerator = ComposerLockGenerator(),
    stateStorage: ComposerNativeStateStorage = .applicationSupport,
    interruptionPoint: ComposerNativeDependencyManagerInterruptionPoint?
  ) {
    self.source = source
    self.platform = platform
    self.installer = installer
    self.lockGenerator = lockGenerator
    self.fileManager = FileManager()
    self.stateStorage = stateStorage
    self.interruptionPoint = interruptionPoint
  }

  public func perform(
    _ operation: ComposerNativeDependencyOperation,
    in projectDirectoryURL: URL,
    dryRun: Bool = false,
    includeDevelopmentPackages: Bool = true,
    auditAfterUpdate: Bool = false,
    progress: (@Sendable (ComposerNativeDependencyEvent) async -> Void)? = nil
  ) async throws -> ComposerNativeDependencyResult {
    let projectURL = projectDirectoryURL.resolvingSymlinksInPath().standardizedFileURL
    try validateProject(projectURL)
    await progress?(.recovering)
    _ = try await recoverInterruptedMutation(in: projectURL)
    try Task.checkCancellation()

    let manifestURL = projectURL.appendingPathComponent("composer.json")
    let lockURL = projectURL.appendingPathComponent("composer.lock")
    let originalManifestData = try Data(contentsOf: manifestURL)
    let originalManifest = try ComposerManifest.decode(from: originalManifestData)
    var manifest = originalManifest
    let originalLock = try existingLockIfRequired(operation, at: lockURL)

    try mutateManifest(&manifest, for: operation)
    await progress?(.resolving)
    let resolution: ComposerResolutionResult
    do {
      resolution = try await resolve(
        manifest: manifest, operation: operation, existingLock: originalLock, progress: progress
      )
    } catch let ComposerDependencyResolverError.resolutionFailed(problem)
      where problem.reason == .packageNotFound
    {
      if case .require(let package, nil, _) = operation, problem.package == package {
        throw ComposerNativeDependencyError.packageVersionUndetermined(package)
      }
      throw ComposerDependencyResolverError.resolutionFailed(problem)
    }

    if case .require(let package, nil, let development) = operation,
      let selected = resolution.packages.first(where: { $0.package.name == package })
    {
      try manifest.setRequirement(
        package: package,
        constraint: Self.suggestedConstraint(for: selected),
        in: development ? .development : .runtime
      )
    }

    let manifestData = try manifest.applyingDependencyEdits(to: originalManifestData, from: originalManifest)
    let lockFile = try lockGenerator.generate(
      manifest: manifest,
      manifestData: manifestData,
      resolution: resolution,
      preservingJSONKeyOrderFrom: originalLock
    )
    let lockData = try lockFile.encoded()
    if dryRun {
      await progress?(.completed)
      return ComposerNativeDependencyResult(
        manifest: manifest,
        lockFile: lockFile,
        installResult: nil,
        mutation: nil,
        isDryRun: true
      )
    }
    let retainedRemoval: String?
    if case .remove(let package, _) = operation {
      let name = package.lowercased()
      let installed = try lockFile.packages()
        + (includeDevelopmentPackages ? lockFile.packages(in: .development) : [])
      retainedRemoval = installed.contains { $0.name == name } ? name : nil
    } else {
      retainedRemoval = nil
    }

    try Task.checkCancellation()
    let journalURL = try activeJournalURL(in: projectURL)
    let journal = try await beginMutation(
      projectURL: projectURL,
      manifestData: manifestData,
      lockData: lockData
    )
    var installedVendor: ComposerVendorTransactionResult?
    do {
      await progress?(.writingProjectFiles)
      var writtenJournal = journal
      writtenJournal.phase = .filesWritten
      try write(writtenJournal, to: journalURL)
      if manifestData != originalManifestData {
        try manifestData.write(to: manifestURL, options: .atomic)
      }
      try lockData.write(to: lockURL, options: .atomic)
      if interruptionPoint == .afterProjectFilesWritten {
        throw ComposerNativeDependencyManagerTestError.simulatedInterruption
      }
      try Task.checkCancellation()

      let installResult = try await installer.install(
        projectDirectoryURL: projectURL,
        options: .init(includeDevelopmentPackages: includeDevelopmentPackages)
      ) { event in
        await progress?(.installing(event))
      }
      installedVendor = installResult.transaction
      if interruptionPoint == .afterVendorInstalled {
        throw ComposerNativeDependencyManagerTestError.simulatedInterruption
      }
      writtenJournal.vendor = VendorRecord(installResult.transaction)
      let mutation = try completeMutation(writtenJournal, activeJournalURL: journalURL)
      if auditAfterUpdate, let repository = source as? ComposerRepositoryClient {
        do {
          let audit = try await ComposerSecurityAdvisoryClient(policyRepository: repository).auditInstalled(
            projectDirectoryURL: projectURL, manifest: manifest, locked: false,
            includeDevelopmentPackages: includeDevelopmentPackages
          )
          await progress?(.postUpdateAudit(audit))
        } catch {
          // Dependency changes are already committed. Reporting failures must
          // leave the installed state and its completed rollback journal intact.
          await progress?(.postUpdateAuditUnavailable)
        }
      }
      await progress?(.completed)
      return ComposerNativeDependencyResult(
        manifest: manifest,
        lockFile: lockFile,
        installResult: installResult,
        mutation: mutation,
        isDryRun: false,
        retainedRemoval: retainedRemoval
      )
    } catch ComposerNativeDependencyManagerTestError.simulatedInterruption {
      throw ComposerNativeDependencyManagerTestError.simulatedInterruption
    } catch {
      if let installedVendor {
        try await installer.rollback(installedVendor)
      }
      try restoreProjectFiles(from: journal)
      try? fileManager.removeItem(at: journalURL)
      try? fileManager.removeItem(at: URL(fileURLWithPath: journal.backupPath))
      throw error
    }
  }

  public func rollback(_ mutation: ComposerNativeMutationResult) async throws {
    let projectURL = mutation.projectDirectoryURL.resolvingSymlinksInPath().standardizedFileURL
    let manifestURL = projectURL.appendingPathComponent("composer.json")
    let lockURL = projectURL.appendingPathComponent("composer.lock")
    let installedManifest = try readInstalledFile(at: manifestURL)
    let installedLock = try readInstalledFile(at: lockURL)
    guard Self.digest(installedManifest) == mutation.installedManifestDigest,
      Self.digest(installedLock) == mutation.installedLockDigest
    else {
      throw ComposerNativeDependencyError.rollbackConflict(projectURL)
    }
    let recordURL = mutation.backupDirectoryURL.appendingPathComponent("mutation.json")
    let journal = try readJournal(at: recordURL)
    guard journal.identifier == mutation.identifier,
      journal.projectPath == projectURL.path,
      journal.backupPath == mutation.backupDirectoryURL.path,
      journal.vendor?.result == mutation.vendorTransaction
    else {
      throw ComposerNativeDependencyError.invalidMutationJournal(recordURL)
    }

    let backup = try readProjectBackup(from: journal)
    do {
      try restoreFile(backup.manifest, at: manifestURL)
      try restoreFile(backup.lock, at: lockURL)
      try await installer.rollback(mutation.vendorTransaction)
    } catch {
      try restoreFile(installedManifest, at: manifestURL)
      try restoreFile(installedLock, at: lockURL)
      throw error
    }
    try? fileManager.removeItem(at: mutation.backupDirectoryURL)
  }

  public func completedMutations(
    in projectDirectoryURL: URL
  ) throws -> [ComposerNativeMutationResult] {
    let projectURL = projectDirectoryURL.resolvingSymlinksInPath().standardizedFileURL
    let root = try projectBackupsURL(in: projectURL)
    guard fileManager.fileExists(atPath: root.path) else {
      return []
    }
    let directories = try fileManager.contentsOfDirectory(
      at: root,
      includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey],
      options: [.skipsHiddenFiles]
    )
    var results: [(Date, ComposerNativeMutationResult)] = []
    for directory in directories {
      let values = try directory.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
      guard values.isDirectory == true, values.isSymbolicLink != true else {
        continue
      }
      let journal = try readJournal(at: directory.appendingPathComponent("mutation.json"))
      guard journal.projectPath == projectURL.path,
        journal.identifier.uuidString == directory.lastPathComponent,
        journal.vendor != nil
      else {
        throw ComposerNativeDependencyError.invalidMutationJournal(directory)
      }
      results.append((journal.createdAt, result(from: journal)))
    }
    return results.sorted { $0.0 > $1.0 }.map(\.1)
  }

  @discardableResult
  public func recoverInterruptedMutation(
    in projectDirectoryURL: URL
  ) async throws -> ComposerNativeMutationResult? {
    let projectURL = projectDirectoryURL.resolvingSymlinksInPath().standardizedFileURL
    let journalURL = try activeJournalURL(in: projectURL)
    guard fileManager.fileExists(atPath: journalURL.path) else {
      return nil
    }
    var journal = try readJournal(at: journalURL)
    guard journal.projectPath == projectURL.path else {
      throw ComposerNativeDependencyError.invalidMutationJournal(journalURL)
    }
    if journal.phase == .prepared {
      try fileManager.removeItem(at: journalURL)
      try? fileManager.removeItem(at: URL(fileURLWithPath: journal.backupPath))
      return nil
    }

    let recovery = try await installer.recoverInterruptedTransaction(in: projectURL)
    if case .completedInstallation(let transaction) = recovery {
      journal.vendor = VendorRecord(transaction)
      return try completeMutation(journal, activeJournalURL: journalURL)
    }
    if recovery == nil {
      let previous = Set(journal.previousVendorTransactionIdentifiers)
      if let transaction = try await installer.completedTransactions(in: projectURL)
        .first(where: { !previous.contains($0.identifier) })
      {
        journal.vendor = VendorRecord(transaction)
        return try completeMutation(journal, activeJournalURL: journalURL)
      }
    }

    try restoreProjectFiles(from: journal)
    try fileManager.removeItem(at: journalURL)
    try? fileManager.removeItem(at: URL(fileURLWithPath: journal.backupPath))
    return nil
  }

  private func resolve(
    manifest: ComposerManifest,
    operation: ComposerNativeDependencyOperation,
    existingLock: ComposerLockFile?,
    progress: (@Sendable (ComposerNativeDependencyEvent) async -> Void)?
  ) async throws -> ComposerResolutionResult {
    let pins = try await pinnedPackages(for: operation, manifest: manifest, lock: existingLock, progress: progress)
    let evaluator = ComposerPolicyEvaluator(
      policy: try ComposerProjectPolicy(manifest: manifest),
      repository: source as? ComposerRepositoryClient
    )
    let resolver = ComposerDependencyResolver(
      source: ProjectPackageSource(upstream: source, lockedPackages: pins, evaluator: evaluator),
      platform: platform
    )
    let result = try await resolver.resolve(
      manifest: manifest,
      includeDevelopmentRequirements: true,
      progress: { event in
        await progress?(Self.dependencyEvent(for: event))
      }
    )
    if await evaluator.incomplete { await progress?(.policySourcesUnavailable) }
    return result
  }

  private func pinnedPackages(
    for operation: ComposerNativeDependencyOperation,
    manifest: ComposerManifest,
    lock: ComposerLockFile?,
    progress: (@Sendable (ComposerNativeDependencyEvent) async -> Void)?
  ) async throws -> [String: ComposerRepositoryPackage] {
    guard let lock else { return [:] }
    let locked = try lock.packages() + lock.packages(in: .development)
    let byName = Dictionary(locked.map { ($0.name, $0) }, uniquingKeysWith: { first, _ in first })
    let rootRequirements = try manifest.requirements().merging(manifest.requirements(in: .development)) { _, development in
      development
    }
    let selected: Set<String>
    let withDependencies: Bool
    switch operation {
    case .updateAll:
      return [:]
    case .updateSelected(let packages, let includeDependencies):
      selected = try await selectedPackageNames(
        packages, locked: Set(byName.keys), roots: Set(rootRequirements.keys), progress: progress
      )
      withDependencies = includeDependencies
    case .require(let package, _, _):
      selected = [package.lowercased()]
      withDependencies = false
    case .remove(let package, _):
      selected = [package.lowercased()]
      withDependencies = true
    }

    let unlocked = withDependencies
      ? try await dependencyClosure(
        startingAt: selected, rootRequirements: rootRequirements, lockedByName: byName,
        minimumStability: ComposerDependencyResolver.parseStability(manifest.minimumStability ?? "stable")
      )
      : selected
    return try byName.filter { !unlocked.contains($0.key) }.mapValues {
      var package = try ComposerRepositoryPackage.decode(.object($0.fields), expectedName: $0.name)
      package.jsonKeyOrders = $0.jsonKeyOrders
      return package
    }
  }

  private func selectedPackageNames(
    _ patterns: [String], locked: Set<String>, roots: Set<String>,
    progress: (@Sendable (ComposerNativeDependencyEvent) async -> Void)?
  ) async throws -> Set<String> {
    let names = locked.union(roots)
    var selected = Set<String>()
    for pattern in patterns {
      try Task.checkCancellation()
      let expression = NSRegularExpression.escapedPattern(for: pattern)
        .replacingOccurrences(of: #"\*"#, with: ".*")
      let matches = names.filter {
        $0.range(of: "\\A" + expression + "\\z", options: [.regularExpression, .caseInsensitive]) != nil
      }
      let packages = matches.filter { !ComposerPlatformPackage.isPlatformName($0) }
      if packages.isEmpty {
        await progress?(.updateSelectionUnmatched(pattern: pattern, platformOnly: !matches.isEmpty))
      }
      selected.formUnion(packages)
    }
    return selected
  }

  private static func dependencyEvent(
    for event: ComposerResolutionEvent
  ) -> ComposerNativeDependencyEvent {
    switch event {
    case .evaluatingPackage(let name, let candidateCount):
      return .resolvingPackage(name: name, candidateCount: candidateCount)
    case .tryingVersion(let package, let version):
      return .tryingVersion(package: package, version: version)
    case .backtracking(let package, let version):
      return .backtracking(package: package, version: version)
    }
  }

  private func mutateManifest(
    _ manifest: inout ComposerManifest,
    for operation: ComposerNativeDependencyOperation
  ) throws {
    switch operation {
    case .updateAll, .updateSelected:
      return
    case .require(let package, let constraint, let development):
      try validatePackageName(package)
      guard package != manifest.name else {
        throw ComposerNativeDependencyError.invalidPackageName(package)
      }
      try manifest.setRequirement(package: package, constraint: nil, in: development ? .runtime : .development)
      try manifest.setRequirement(
        package: package,
        constraint: constraint ?? "*",
        in: development ? .development : .runtime
      )
    case .remove(let package, let development):
      let name = package.lowercased()
      try validatePackageName(name)
      let runtime = try manifest.requirements().keys.first { $0.lowercased() == name }
      let section: ComposerRequirementSection = (development ?? (runtime == nil)) ? .development : .runtime
      let key = try manifest.requirements(in: section).keys.first { $0.lowercased() == name }
      if let key {
        try manifest.setRequirement(package: key, constraint: nil, in: section)
      }
      if var config = manifest["config"]?.objectValue,
        var plugins = config["allow-plugins"]?.objectValue,
        plugins.removeValue(forKey: name) != nil
      {
        config["allow-plugins"] = plugins.isEmpty ? nil : .object(plugins)
        manifest["config"] = .object(config)
      }
    }
  }

  private func existingLockIfRequired(
    _ operation: ComposerNativeDependencyOperation,
    at lockURL: URL
  ) throws -> ComposerLockFile? {
    let exists = fileManager.fileExists(atPath: lockURL.path)
    if case .updateSelected = operation, !exists {
      throw ComposerNativeDependencyError.composerLockMissing(lockURL)
    }
    return exists ? try ComposerLockFile.decode(from: Data(contentsOf: lockURL)) : nil
  }

  private func dependencyClosure(
    startingAt roots: Set<String>,
    rootRequirements: [String: String],
    lockedByName: [String: ComposerLockedPackage],
    minimumStability: ComposerStability
  ) async throws -> Set<String> {
    let otherRoots = Set(rootRequirements.keys).subtracting(roots)
    let lockedRequirements = try lockedByName.values.filter { !roots.contains($0.name) }.map {
      try $0.requirements()
    }
    var pending: [(String, String)] = []
    for name in roots.sorted(by: >) {
      let constraints = Set(rootRequirements[name].map { [$0] } ?? lockedRequirements.compactMap { $0[name] })
      pending += constraints.sorted(by: >).map { (name, $0) }
    }
    var processed: [String: Set<String>] = [:]
    var loaded: [String: [ComposerRepositoryPackage]] = [:]
    while let (name, requested) = pending.popLast() {
      try Task.checkCancellation()
      let text = rootRequirements[name] ?? requested
      guard !otherRoots.contains(name), !ComposerPlatformPackage.isPlatformName(name),
        processed[name, default: []].insert(text).inserted
      else { continue }
      let constraint = try ComposerConstraint.parse(text)
      let stability = rootRequirements[name].flatMap(ComposerDependencyResolver.stabilityFlag)
        ?? minimumStability
      if loaded[name] == nil {
        loaded[name] = try await source.packages(named: name, includeDevelopmentVersions: stability == .development)
        if let locked = lockedByName[name] {
          pending.append(contentsOf: try locked.requirements().sorted { $0.key > $1.key })
        }
      }
      for package in loaded[name] ?? [] {
        guard let version = try? ComposerVersion(package.normalizedVersion ?? package.version),
          version.stability >= stability,
          constraint.matches(version)
        else { continue }
        pending.append(contentsOf: try package.requirements().sorted { $0.key > $1.key })
        pending.append(contentsOf: try package.replaces().keys.sorted(by: >).compactMap {
          lockedByName[$0] == nil ? nil : ($0, "*")
        })
      }
    }
    return Set(processed.keys).union(roots)
  }

  private func beginMutation(
    projectURL: URL,
    manifestData: Data,
    lockData: Data
  ) async throws -> MutationJournal {
    let stateURL = try stateDirectoryURL(in: projectURL)
    try fileManager.createDirectory(at: stateURL, withIntermediateDirectories: true)
    let journalURL = stateURL.appendingPathComponent("active-project-mutation.json")
    guard !fileManager.fileExists(atPath: journalURL.path) else {
      throw ComposerNativeDependencyError.interruptedMutationExists(journalURL)
    }
    let identifier = UUID()
    let backupURL = stateURL
      .appendingPathComponent("project-backups", isDirectory: true)
      .appendingPathComponent(identifier.uuidString, isDirectory: true)
    try fileManager.createDirectory(at: backupURL, withIntermediateDirectories: true)
    let manifestURL = projectURL.appendingPathComponent("composer.json")
    let lockURL = projectURL.appendingPathComponent("composer.lock")
    let manifestExisted = fileManager.fileExists(atPath: manifestURL.path)
    let lockExisted = fileManager.fileExists(atPath: lockURL.path)
    if manifestExisted {
      try fileManager.copyItem(
        at: manifestURL,
        to: backupURL.appendingPathComponent("composer.json")
      )
    }
    if lockExisted {
      try fileManager.copyItem(at: lockURL, to: backupURL.appendingPathComponent("composer.lock"))
    }
    let previousTransactions = try await installer.completedTransactions(in: projectURL)
      .map(\.identifier)
    let journal = MutationJournal(
      identifier: identifier,
      projectPath: projectURL.path,
      backupPath: backupURL.path,
      createdAt: Date(),
      manifestExisted: manifestExisted,
      lockExisted: lockExisted,
      installedManifestDigest: Self.digest(manifestData),
      installedLockDigest: Self.digest(lockData),
      previousVendorTransactionIdentifiers: previousTransactions,
      phase: .prepared,
      vendor: nil
    )
    try write(journal, to: journalURL)
    return journal
  }

  private func completeMutation(
    _ journal: MutationJournal,
    activeJournalURL: URL
  ) throws -> ComposerNativeMutationResult {
    guard journal.vendor != nil else {
      throw ComposerNativeDependencyError.invalidMutationJournal(activeJournalURL)
    }
    let backupURL = URL(fileURLWithPath: journal.backupPath)
    try write(journal, to: backupURL.appendingPathComponent("mutation.json"))
    try fileManager.removeItem(at: activeJournalURL)
    return result(from: journal)
  }

  private func result(from journal: MutationJournal) -> ComposerNativeMutationResult {
    ComposerNativeMutationResult(
      identifier: journal.identifier,
      projectDirectoryURL: URL(fileURLWithPath: journal.projectPath),
      backupDirectoryURL: URL(fileURLWithPath: journal.backupPath),
      vendorTransaction: journal.vendor!.result,
      installedManifestDigest: journal.installedManifestDigest,
      installedLockDigest: journal.installedLockDigest
    )
  }

  private func restoreProjectFiles(from journal: MutationJournal) throws {
    let projectURL = URL(fileURLWithPath: journal.projectPath)
    let backup = try readProjectBackup(from: journal)
    try restoreFile(backup.manifest, at: projectURL.appendingPathComponent("composer.json"))
    try restoreFile(backup.lock, at: projectURL.appendingPathComponent("composer.lock"))
  }

  private func readProjectBackup(from journal: MutationJournal) throws -> (manifest: Data?, lock: Data?) {
    let backupURL = URL(fileURLWithPath: journal.backupPath)
    let manifest = journal.manifestExisted
      ? try Data(contentsOf: backupURL.appendingPathComponent("composer.json")) : nil
    let lock = journal.lockExisted
      ? try Data(contentsOf: backupURL.appendingPathComponent("composer.lock")) : nil
    return (manifest, lock)
  }

  private func restoreFile(_ contents: Data?, at destination: URL) throws {
    if let contents {
      try contents.write(to: destination, options: .atomic)
    } else if fileManager.fileExists(atPath: destination.path) {
      try fileManager.removeItem(at: destination)
    }
  }

  private func validateProject(_ url: URL) throws {
    var isDirectory: ObjCBool = false
    guard fileManager.fileExists(atPath: url.path, isDirectory: &isDirectory), isDirectory.boolValue
    else {
      throw ComposerNativeDependencyError.projectDirectoryMissing(url)
    }
    let manifestURL = url.appendingPathComponent("composer.json")
    guard fileManager.fileExists(atPath: manifestURL.path) else {
      throw ComposerNativeDependencyError.composerManifestMissing(manifestURL)
    }
  }

  private func validatePackageName(_ package: String) throws {
    guard ComposerPackageName.isValid(package), package == package.lowercased() else {
      throw ComposerNativeDependencyError.invalidPackageName(package)
    }
  }

  private func stateDirectoryURL(in projectURL: URL) throws -> URL {
    try stateStorage.stateDirectory(for: projectURL, fileManager: fileManager)
  }

  private func activeJournalURL(in projectURL: URL) throws -> URL {
    try stateDirectoryURL(in: projectURL)
      .appendingPathComponent("active-project-mutation.json")
  }

  private func projectBackupsURL(in projectURL: URL) throws -> URL {
    try stateDirectoryURL(in: projectURL).appendingPathComponent(
      "project-backups",
      isDirectory: true
    )
  }

  private func write(_ journal: MutationJournal, to url: URL) throws {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
    try encoder.encode(journal).write(to: url, options: .atomic)
  }

  private func readJournal(at url: URL) throws -> MutationJournal {
    do {
      return try JSONDecoder().decode(MutationJournal.self, from: Data(contentsOf: url))
    } catch {
      throw ComposerNativeDependencyError.invalidMutationJournal(url)
    }
  }

  private func readInstalledFile(at url: URL) throws -> Data {
    guard fileManager.fileExists(atPath: url.path) else {
      throw ComposerNativeDependencyError.rollbackConflict(url)
    }
    return try Data(contentsOf: url)
  }

  private static func digest(_ data: Data) -> String {
    SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
  }

  private static func suggestedConstraint(for package: ComposerResolvedPackage) -> String {
    let version: ComposerVersion
    if package.parsedVersion.stability == .development {
      guard let alias = package.package.branchAlias,
        let parsed = ComposerDependencyResolver.parseBranchAlias(alias), parsed.major != 9_999_999
      else { return package.package.version }
      version = parsed
    } else {
      version = package.parsedVersion
    }
    let minor = version.minor == 9_999_999 ? 0 : version.minor
    let patch = version.patch == 9_999_999 ? 0 : version.patch
    let base = version.major > 0 ? "^\(version.major).\(minor)" : "^0.\(minor).\(patch)"
    let flag: String
    switch version.stability {
    case .stable: return base
    case .development: flag = "dev"
    case .alpha: flag = "alpha"
    case .beta: flag = "beta"
    case .releaseCandidate: flag = "RC"
    }
    return base + "@" + flag
  }
}

private struct ProjectPackageSource: ComposerVirtualPackageSource {
  let upstream: any ComposerPackageSource
  let lockedPackages: [String: ComposerRepositoryPackage]
  let evaluator: ComposerPolicyEvaluator

  func packages(
    named packageName: String,
    includeDevelopmentVersions: Bool
  ) async throws -> [ComposerRepositoryPackage] {
    if let package = lockedPackages[packageName] {
      return try await evaluator.applying(to: [package], scope: .install)
    }
    let packages = try await upstream.packages(
      named: packageName,
      includeDevelopmentVersions: includeDevelopmentVersions
    )
    return try await evaluator.applying(to: packages, scope: .update)
  }

  func providerPackages(
    for packageName: String,
    includeDevelopmentVersions: Bool
  ) async throws -> [ComposerRepositoryPackage] {
    let locked = try lockedPackages.values.filter {
      try $0.provides()[packageName] != nil || $0.replaces()[packageName] != nil
    }
    let remote: [ComposerRepositoryPackage]
    if let source = upstream as? any ComposerVirtualPackageSource, source.discoversVirtualCandidates {
      remote = try await source.providerPackages(
        for: packageName, includeDevelopmentVersions: includeDevelopmentVersions
      )
    } else {
      remote = []
    }
    let groups = Dictionary(grouping: remote.filter { lockedPackages[$0.name] == nil }, by: \.name)
    var result: [ComposerRepositoryPackage] = []
    for package in locked.sorted(by: { $0.name < $1.name }) {
      result += try await evaluator.applying(to: [package], scope: .install)
    }
    for group in groups.keys.sorted() {
      result += try await evaluator.applying(to: groups[group] ?? [], scope: .update)
    }
    return result
  }
}
