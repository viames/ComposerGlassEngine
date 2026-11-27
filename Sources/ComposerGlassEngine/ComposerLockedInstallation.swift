import Foundation

enum ComposerLockedInstallation {
  struct RootGap {
    let section: ComposerRequirementSection
    let link: ComposerResolutionRequirement
    let lockedVersion: String?
  }

  private struct Capability {
    let owner: String
    let constraint: ComposerConstraint
  }

  static func missingRootRequirements(
    manifest: ComposerManifest, lock: ComposerLockFile
  ) throws -> [RootGap] {
    let root = try manifest.fixedLinks().mapValues { [Capability(owner: "", constraint: $0)] }
    let runtime = try lock.packages()
    let development = try lock.packages(in: .development)
    var available = root
    var findings: [RootGap] = []
    let aliases = lock["aliases"]?.arrayValue ?? []
    for (section, packages) in [(ComposerRequirementSection.runtime, runtime), (.development, development)] {
      for locked in packages {
        let package = try ComposerRepositoryPackage.decode(.object(locked.fields), expectedName: locked.name)
        try index(package, aliases: aliases, in: &available)
      }
      let allPackages = section == .runtime ? runtime : runtime + development
      for link in try missingRoots(manifest.orderedRequirements(in: section), in: available) {
        findings.append(.init(
          section: section, link: link,
          lockedVersion: allPackages.first { $0.name == link.package }?.version
        ))
      }
    }
    return findings
  }

  static func validate(
    manifest: ComposerManifest, lock: ComposerLockFile, includeDevelopment: Bool,
    platform: ComposerResolutionPlatform?
  ) throws {
    var versions = platform?.packages
    if let overrides = lock["platform-overrides"]?.objectValue, versions != nil {
      for (name, value) in overrides {
        if let version = value.stringValue { versions?[name] = try ComposerVersion(version) }
        else if value.boolValue == false { versions?.removeValue(forKey: name) }
      }
    }

    let runtime = try lock.packages()
    let development = includeDevelopment ? try lock.packages(in: .development) : []
    let packages = try (runtime + development).map {
      try ComposerRepositoryPackage.decode(.object($0.fields), expectedName: $0.name)
    }
    let aliases = lock["aliases"]?.arrayValue ?? []
    let root = try manifest.fixedLinks().mapValues { [Capability(owner: "", constraint: $0)] }
    var available = root
    for package in packages.prefix(runtime.count) {
      try index(package, aliases: aliases, in: &available)
    }
    let require = try manifest.requirements()
    let requireDev = includeDevelopment ? try manifest.requirements(in: .development) : [:]
    let allowMissing = manifest["config"]?.objectValue?["allow-missing-requirements"]?.boolValue == true
    if !allowMissing, let missing = try missingRoots(manifest.orderedRequirements(in: .runtime), in: available).first {
      throw ComposerNativeInstallError.missingLockedRequirement(missing)
    }
    for package in packages.dropFirst(runtime.count) {
      try index(package, aliases: aliases, in: &available)
    }
    if !allowMissing, includeDevelopment,
      let missing = try missingRoots(manifest.orderedRequirements(in: .development), in: available).first
    {
      throw ComposerNativeInstallError.missingLockedRequirement(missing)
    }

    for package in packages {
      try Task.checkCancellation()
      try check(
        package.requirements(), requiredBy: package.name,
        selfVersion: package.normalizedVersion ?? package.version, in: available, platform: versions
      )
      try checkConflicts(package.conflicts(), with: package.name, in: available, platform: versions)
    }
    try checkConflicts(manifest.requirements(in: .conflict), with: manifest.name, in: available, platform: versions)

    var platformRequirements = lock["platform"]?.objectValue?.compactMapValues(\.stringValue) ?? [:]
    if includeDevelopment {
      platformRequirements.merge(lock["platform-dev"]?.objectValue?.compactMapValues(\.stringValue) ?? [:]) {
        _, development in development
      }
    }
    let roots = require.merging(requireDev) { _, development in development }
    platformRequirements.merge(roots.filter { ComposerPlatformPackage.isPlatformName($0.key) }) { _, root in root }
    try check(platformRequirements, requiredBy: nil, in: available, platform: versions)
  }

  private static func index(
    _ package: ComposerRepositoryPackage, aliases: [JSONValue], in available: inout [String: [Capability]]
  ) throws {
    var versions = [package.normalizedVersion ?? package.version]
    if let alias = package.branchAlias { versions.append(alias) }
    for alias in aliases {
      guard let fields = alias.objectValue, fields["package"]?.stringValue == package.name,
        fields["version"]?.stringValue == versions[0] || fields["version"]?.stringValue == package.version,
        let version = fields["alias_normalized"]?.stringValue ?? fields["alias"]?.stringValue
      else { continue }
      versions.append(version)
    }
    func add(_ name: String, _ constraint: String) throws {
      let texts = constraint == "self.version" ? versions : [constraint]
      for text in texts {
        available[name, default: []].append(.init(owner: package.name, constraint: try ComposerConstraint.parse(text)))
      }
    }
    try add(package.name, "self.version")
    for links in [try package.provides(), try package.replaces()] {
      for (name, constraint) in links { try add(name, constraint) }
    }
  }

  private static func missingRoots(
    _ roots: [(String, String)], in available: [String: [Capability]]
  ) throws -> [ComposerResolutionRequirement] {
    var missing: [ComposerResolutionRequirement] = []
    for (name, text) in roots
      where !ComposerPlatformPackage.isPlatformName(name) && text != "self.version"
    {
      let link = try ComposerSolverLink(.init(package: name, constraint: text))
      if available[name]?.contains(where: { $0.constraint.overlaps(link.constraint) }) != true {
        missing.append(link.requirement)
      }
    }
    return missing
  }

  private static func check(
    _ requirements: [String: String], requiredBy: String?, selfVersion: String? = nil,
    in available: [String: [Capability]], platform: [String: ComposerVersion]?
  ) throws {
    for (name, text) in requirements.sorted(by: { $0.key < $1.key }) {
      let link = try ComposerSolverLink(.init(
        package: name, constraint: text == "self.version" ? selfVersion ?? text : text, requiredBy: requiredBy
      ))
      if available[name]?.contains(where: { $0.constraint.overlaps(link.constraint) }) == true { continue }
      let reason: ComposerResolutionProblemReason
      if ComposerPlatformPackage.isPlatformName(name) {
        guard let platform else { continue }
        if let actual = platform[name] {
          if link.constraint.matches(actual) { continue }
          reason = .platformVersionMismatch(actualVersion: actual.normalized)
        } else {
          reason = .platformPackageUnavailable
        }
      } else {
        reason = available[name] == nil ? .packageNotFound : .noCompatibleVersion
      }
      throw ComposerDependencyResolverError.resolutionFailed(.init(
        package: name, reason: reason, requirements: [link.requirement]
      ))
    }
  }

  private static func checkConflicts(
    _ conflicts: [String: String], with owner: String?, in available: [String: [Capability]],
    platform: [String: ComposerVersion]?
  ) throws {
    for (name, text) in conflicts.sorted(by: { $0.key < $1.key }) where name != owner {
      let link = try ComposerSolverLink(.init(package: name, constraint: text, requiredBy: owner))
      if platform?[name].map(link.constraint.matches) == true
        || available[name]?.contains(where: { $0.owner != owner && $0.constraint.overlaps(link.constraint) }) == true
      {
        throw ComposerDependencyResolverError.resolutionFailed(.init(
          package: name, reason: .packageConflict(conflictingPackage: name, constraint: text),
          requirements: [link.requirement]
        ))
      }
    }
  }
}
