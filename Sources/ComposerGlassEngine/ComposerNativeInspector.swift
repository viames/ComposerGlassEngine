import Foundation

public enum ComposerValidationIssueCode: String, Equatable, Sendable {
  case lockFileMissing
  case lockFileStale
  case missingPackageName
  case invalidPackageName
  case invalidConstraint
  case duplicateRuntimeAndDevelopmentRequirement
  case unsupportedComposerPlugin
  case missingDescription
  case missingLicense
  case deprecatedLicense
  case explicitVersion
  case missingLockedRequirement
}

public struct ComposerValidationIssue: Equatable, Sendable {
  public let code: ComposerValidationIssueCode
  public let field: String?
  public let package: String?
  public let value: String?
  public let constraint: String?

  public init(
    code: ComposerValidationIssueCode,
    field: String? = nil,
    package: String? = nil,
    value: String? = nil,
    constraint: String? = nil
  ) {
    self.code = code
    self.field = field
    self.package = package
    self.value = value
    self.constraint = constraint
  }
}

public struct ComposerNativeValidationResult: Equatable, Sendable {
  public let errors: [ComposerValidationIssue]
  public let warnings: [ComposerValidationIssue]
  public let publishErrors: [ComposerValidationIssue]
  public let lockErrors: [ComposerValidationIssue]
  public let lockWarnings: [ComposerValidationIssue]

  public init(
    errors: [ComposerValidationIssue], warnings: [ComposerValidationIssue],
    publishErrors: [ComposerValidationIssue] = [], lockErrors: [ComposerValidationIssue] = [],
    lockWarnings: [ComposerValidationIssue] = []
  ) {
    self.errors = errors + publishErrors + lockErrors
    self.warnings = warnings
    self.publishErrors = publishErrors
    self.lockErrors = lockErrors
    self.lockWarnings = lockWarnings
  }

  public var isValid: Bool { errors.isEmpty }
  public func exitCode(strict: Bool = false) -> Int32 {
    if errors.contains(where: { $0.code == .invalidConstraint }) { return 1 }
    return !isValid ? 2 : (strict && !warnings.isEmpty ? 1 : 0)
  }
}

public struct ComposerNativePackageInfo: Equatable, Sendable {
  public let name: String
  public let version: String
  public let description: String?
  public let type: String?
  public let isDevelopment: Bool
  public let directRequirement: Bool
  public let homepage: String?
  public let source: String?
  public let releasedAt: String?
  public let displayVersion: String

  public init(
    name: String,
    version: String,
    description: String?,
    type: String?,
    isDevelopment: Bool,
    directRequirement: Bool,
    homepage: String? = nil,
    source: String? = nil,
    releasedAt: String? = nil,
    displayVersion: String? = nil
  ) {
    self.name = name
    self.version = version
    self.description = description
    self.type = type
    self.isDevelopment = isDevelopment
    self.directRequirement = directRequirement
    self.homepage = homepage
    self.source = source
    self.releasedAt = releasedAt
    self.displayVersion = displayVersion ?? version
  }
}

public struct ComposerNativeOutdatedPackage: Equatable, Sendable {
  public let package: ComposerNativePackageInfo
  public let latestVersion: String
  public let latestCompatibleVersion: String?
  public let latestReleaseDate: String?
  public let latestStatus: String
  public let abandoned: JSONValue

  public init(
    package: ComposerNativePackageInfo,
    latestVersion: String,
    latestCompatibleVersion: String?,
    latestReleaseDate: String? = nil,
    latestStatus: String = "update-possible",
    abandoned: JSONValue = .bool(false)
  ) {
    self.package = package
    self.latestVersion = latestVersion
    self.latestCompatibleVersion = latestCompatibleVersion
    self.latestReleaseDate = latestReleaseDate
    self.latestStatus = latestStatus
    self.abandoned = abandoned
  }
}

public enum ComposerNativeInspectorError: Error, Equatable, Sendable {
  case composerManifestMissing(URL)
  case composerLockMissing(URL)
  case validationFileUnreadable(URL)
}

public actor ComposerNativeInspector {
  private let source: any ComposerPackageSource
  private let fileManager: FileManager

  public init(source: any ComposerPackageSource) {
    self.source = source
    self.fileManager = FileManager()
  }

  public func validate(
    projectDirectoryURL: URL, checkPublish: Bool = true, checkLock: Bool = true,
    checkVersion: Bool = true, forceCheckLock: Bool = false
  ) throws -> ComposerNativeValidationResult {
    let manifestURL = projectDirectoryURL.appendingPathComponent("composer.json")
    guard fileManager.isReadableFile(atPath: manifestURL.path) else {
      throw ComposerNativeInspectorError.validationFileUnreadable(manifestURL)
    }
    let manifestData = try Data(contentsOf: manifestURL)
    let manifest = try ComposerManifest.decode(from: manifestData)
    var errors: [ComposerValidationIssue] = []
    var warnings: [ComposerValidationIssue] = []
    var publishErrors: [ComposerValidationIssue] = []
    var lockErrors: [ComposerValidationIssue] = []

    if let name = manifest.name {
      if !ComposerPackageName.isValid(name) || name != name.lowercased() {
        errors.append(.init(code: .invalidPackageName, field: "name", value: name))
      }
    } else if checkPublish {
      publishErrors.append(.init(code: .missingPackageName, field: "name"))
    }
    if checkPublish && manifest["description"] == nil {
      publishErrors.append(.init(code: .missingDescription, field: "description"))
    }
    let licenses = manifest["license"]?.arrayValue?.compactMap(\.stringValue)
      ?? manifest["license"]?.stringValue.map { [$0] } ?? []
    if licenses.allSatisfy(\.isEmpty) {
      warnings.append(.init(code: .missingLicense))
    } else {
      for license in licenses where license.range(
        of: #"^[AL]?GPL-[123](\.[01])?\+?$"#, options: [.regularExpression, .caseInsensitive]
      ) != nil {
        warnings.append(.init(code: .deprecatedLicense, value: license))
      }
    }
    if checkVersion && manifest["version"] != nil {
      warnings.append(.init(code: .explicitVersion))
    }

    let sections: [ComposerRequirementSection] = [
      .runtime, .development, .conflict, .provide, .replace,
    ]
    for section in sections {
      for (package, value) in try manifest.requirements(in: section).sorted(by: { $0.key < $1.key })
      {
        if !ComposerPackageName.isValid(package) || package != package.lowercased() {
          errors.append(
            .init(code: .invalidPackageName, field: section.rawValue, package: package)
          )
        } else if value != "self.version", (try? ComposerConstraint.parse(value)) == nil {
          errors.append(
            .init(
              code: .invalidConstraint,
              field: section.rawValue,
              package: package,
              value: value
            )
          )
        }
      }
    }
    let developmentNames = Set(try manifest.requirements(in: .development).keys)
    let duplicates = try manifest.orderedRequirements(in: .runtime).map(\.0).filter(developmentNames.contains)
    if !duplicates.isEmpty {
      warnings.append(
        .init(code: .duplicateRuntimeAndDevelopmentRequirement, package: duplicates.joined(separator: ", "))
      )
    }

    let lockURL = projectDirectoryURL.appendingPathComponent("composer.lock")
    if fileManager.fileExists(atPath: lockURL.path) {
      let lock = try ComposerLockFile.decode(from: Data(contentsOf: lockURL))
      if try !lock.isFresh(for: manifestData) {
        lockErrors.append(.init(code: .lockFileStale, field: "composer.lock"))
      }
      for missing in try ComposerLockedInstallation.missingRootRequirements(manifest: manifest, lock: lock) {
        lockErrors.append(.init(
          code: .missingLockedRequirement, field: missing.section.rawValue, package: missing.link.package,
          value: missing.lockedVersion, constraint: missing.link.constraint
        ))
      }
    }
    let enforceLock = forceCheckLock || (checkLock && manifest["config"]?.objectValue?["lock"]?.boolValue != false)
    return ComposerNativeValidationResult(
      errors: errors, warnings: warnings, publishErrors: publishErrors,
      lockErrors: enforceLock ? lockErrors : [], lockWarnings: enforceLock ? [] : lockErrors
    )
  }

  public func show(projectDirectoryURL: URL) throws -> [ComposerNativePackageInfo] {
    let manifest = try readManifest(in: projectDirectoryURL)
    let installed = try ComposerInstalledRepository.read(
      in: projectDirectoryURL, manifest: manifest, onlyReadablePackages: true
    )
    let direct = Set(try manifest.requirements().keys)
      .union(try manifest.requirements(in: .development).keys)
    return installed.packages.sorted { $0.name < $1.name }.map {
      ComposerNativePackageInfo(
        name: $0.name,
        version: $0.version,
        description: $0.packageDescription,
        type: $0.packageType,
        isDevelopment: installed.developmentNames.contains($0.name),
        directRequirement: direct.contains($0.name),
        homepage: $0["homepage"]?.stringValue,
        source: $0["support"]?.objectValue?["source"]?.stringValue.flatMap { $0.isEmpty ? nil : $0 }
          ?? $0["source"]?.objectValue?["url"]?.stringValue,
        releasedAt: $0["time"]?.stringValue,
        displayVersion: Self.fullVersion($0.version, fields: $0.fields)
      )
    }
  }

  public func hasNonPlatformRequirements(projectDirectoryURL: URL) throws -> Bool {
    let manifest = try readManifest(in: projectDirectoryURL)
    let runtime = try manifest.requirements()
    let development = try manifest.requirements(in: .development)
    return runtime.keys.contains { !ComposerPlatformPackage.isPlatformName($0) }
      || development.keys.contains { !ComposerPlatformPackage.isPlatformName($0) }
  }

  public func outdated(
    projectDirectoryURL: URL,
    platform: ComposerResolutionPlatform? = nil
  ) async throws -> [ComposerNativeOutdatedPackage] {
    let manifest = try readManifest(in: projectDirectoryURL)
    let installed = try show(projectDirectoryURL: projectDirectoryURL)
    let cooldown = try ComposerCooldownPolicy(manifest: manifest)
    let withheldInstalledNames: Set<String>
    if let cooldown {
      let repository = try ComposerInstalledRepository.read(
        in: projectDirectoryURL, manifest: manifest, onlyReadablePackages: true
      )
      withheldInstalledNames = Set(repository.packages.filter { cooldown.withholds($0) }.map(\.name))
    } else {
      withheldInstalledNames = []
    }
    let rootConstraints = try manifest.requirements().merging(
      manifest.requirements(in: .development)
    ) { runtime, _ in runtime }
    var result: [ComposerNativeOutdatedPackage] = []
    for package in installed {
      try Task.checkCancellation()
      guard let current = Self.packageVersion(package.version) else { continue }
      let minimumStability = try ComposerDependencyResolver.stabilityFlag(
        in: rootConstraints[package.name] ?? ""
      ) ?? ComposerDependencyResolver.parseStability(manifest.minimumStability ?? "stable")
      let candidates = try await source.packages(
        named: package.name,
        includeDevelopmentVersions: minimumStability == .development || current.branchName != nil
      ).compactMap { metadata -> (ComposerRepositoryPackage, ComposerVersion)? in
        guard let version = Self.packageVersion(metadata.normalizedVersion ?? metadata.version),
          version.stability >= minimumStability,
          current.branchName == nil || current.branchName == version.branchName,
          cooldown?.withholds(metadata) != true,
          manifest.preferStable != true || !withheldInstalledNames.contains(package.name)
            || version.stability >= current.stability
        else {
          return nil
        }
        return (metadata, version)
      }.sorted {
        if manifest.preferStable == true, min($0.1.stability, current.stability) != min($1.1.stability, current.stability) {
          return $0.1.stability > $1.1.stability
        }
        return $0.1 > $1.1
      }
      let versions = try candidates.filter { try Self.isInstallable($0.0, platform: platform) }
      let latest = versions.first
      if latest == nil && (!candidates.isEmpty || withheldInstalledNames.contains(package.name)) { continue }
      let latestVersion = latest.map { Self.fullVersion($0.0.version, fields: $0.0.fields) } ?? "[none matched]"
      let abandoned = latest?.0["abandoned"] ?? .bool(false)
      if latestVersion == package.displayVersion && abandoned == .bool(false) { continue }
      let compatible: String?
      if let rootConstraint = rootConstraints[package.name],
        let constraint = try? ComposerConstraint.parse(rootConstraint)
      {
        compatible = versions.first(where: { constraint.matches($0.1) })?.0.version
      } else {
        compatible = latest?.0.version
      }
      let status: String
      if latest == nil || latestVersion == package.displayVersion {
        status = "up-to-date"
      } else if let latest, (try? ComposerConstraint.parse(
        current.branchName ?? "^" + current.normalized
      ))?.matches(latest.1) == true {
        status = "semver-safe-update"
      } else {
        status = "update-possible"
      }
      result.append(
        ComposerNativeOutdatedPackage(
          package: package,
          latestVersion: latestVersion,
          latestCompatibleVersion: compatible,
          latestReleaseDate: latest?.0["time"]?.stringValue,
          latestStatus: status,
          abandoned: abandoned
        )
      )
    }
    return result.sorted { $0.package.name < $1.package.name }
  }

  private static func packageVersion(_ version: String) -> ComposerVersion? {
    (try? ComposerVersion(version)) ?? ComposerDependencyResolver.parseBranchAlias(version)
  }

  private static func fullVersion(_ version: String, fields: [String: JSONValue]) -> String {
    guard packageVersion(fields["version_normalized"]?.stringValue ?? version)?.stability == .development
    else { return version }
    let source = fields["source"]?.objectValue
    let kind = source?["type"]?.stringValue
    let dist = fields["dist"]?.objectValue?["reference"]?.stringValue
    guard kind == "git" || kind == "hg" || (kind == nil && dist?.isEmpty == false)
    else { return version }
    let ref = source?["reference"]?.stringValue.flatMap { $0.isEmpty ? nil : $0 } ?? dist
    guard let ref else { return version }
    return version + " " + (ref.utf8.count == 40 ? String(ref.prefix(7)) : ref)
  }

  private func readManifest(in projectURL: URL) throws -> ComposerManifest {
    let url = projectURL.appendingPathComponent("composer.json")
    guard fileManager.fileExists(atPath: url.path) else {
      throw ComposerNativeInspectorError.composerManifestMissing(url)
    }
    return try ComposerManifest.decode(from: Data(contentsOf: url))
  }

  private static func isInstallable(
    _ package: ComposerRepositoryPackage,
    platform: ComposerResolutionPlatform?
  ) throws -> Bool {
    guard let platform else { return true }
    return try package.requirements().allSatisfy { name, requirement in
      guard ComposerPlatformPackage.isPlatformName(name) else { return true }
      guard let version = platform.version(for: name) else { return false }
      return try ComposerConstraint.parse(requirement).matches(version)
    }
  }
}

struct ComposerInstalledRepository {
  let packages: [ComposerLockedPackage]
  let developmentNames: Set<String>
  let developmentMode: Bool

  static func vendorRelativePath(for package: ComposerLockedPackage) throws -> String? {
    if package.packageType == "metapackage" || package["install-path"] == .null { return nil }
    guard let path = package["install-path"]?.stringValue else { return package.name }
    let relative = path.hasPrefix("../") ? String(path.dropFirst(3)) : "composer/" + path
    let segments = relative.split(separator: "/").filter { $0 != "." }
    guard !path.hasPrefix("/"), !path.contains("\\"), !path.utf8.contains(0),
      !segments.isEmpty, !segments.contains("..")
    else {
      throw ComposerAutoloadGenerationError.unsafePath(package: package.name, path: path)
    }
    return segments.joined(separator: "/")
  }

  static func read(
    in directory: URL, manifest: ComposerManifest, onlyReadablePackages: Bool = false
  ) throws -> Self {
    let vendorDirectory = manifest["config"]?.objectValue?["vendor-dir"]?.stringValue ?? "vendor"
    let base = URL(fileURLWithPath: directory.path, isDirectory: true)
    let vendorURL = URL(fileURLWithPath: vendorDirectory, relativeTo: base)
    let url = vendorURL.appendingPathComponent("composer/installed.json")
    let data: Data
    do {
      data = try Data(contentsOf: url)
    } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
      return Self(packages: [], developmentNames: [], developmentMode: false)
    }
    let json = try JSONDecoder().decode(JSONValue.self, from: data)
    let names = Set(json.objectValue?["dev-package-names"]?.arrayValue?.compactMap(\.stringValue) ?? [])
    guard let entries = json.arrayValue ?? json.objectValue?["packages"]?.arrayValue else {
      throw ComposerLockError.invalidField("packages")
    }
    var packages = try entries.map { entry in
      guard let fields = entry.objectValue,
        let name = fields["name"]?.stringValue,
        let version = fields["version"]?.stringValue
      else {
        throw ComposerLockError.invalidField("packages")
      }
      return try ComposerLockedPackage(name: name, version: version, fields: fields)
    }
    if onlyReadablePackages {
      packages = try packages.filter { package in
        guard let path = try vendorRelativePath(for: package) else { return true }
        return FileManager.default.isReadableFile(atPath: vendorURL.appendingPathComponent(path).path)
      }
    }
    return Self(
      packages: packages, developmentNames: names,
      developmentMode: json.objectValue?["dev"]?.boolValue == true
    )
  }
}
