import Foundation

public enum ComposerLockGeneratorError: Error, Equatable, Sendable {
  case resolvedPackageMissing(String)
  case invalidResolvedPackage(String)
}

/// Builds a deterministic `composer.lock` document from a root manifest and a
/// completed native resolution. Repository metadata is preserved so the result
/// can be installed without consulting package metadata again.
public struct ComposerLockGenerator: Sendable {
  public let pluginAPIVersion: String

  public init(
    pluginAPIVersion: String = ComposerUpstreamPlatformVersions.pluginAPI
  ) {
    self.pluginAPIVersion = pluginAPIVersion
  }

  public func generate(
    manifest: ComposerManifest,
    manifestData: Data,
    resolution: ComposerResolutionResult,
    preservingJSONKeyOrderFrom existingLock: ComposerLockFile? = nil
  ) throws -> ComposerLockFile {
    let resolvedByName = Dictionary(
      uniqueKeysWithValues: resolution.packages.map { ($0.package.name, $0.package) }
    )
    let runtimeNames = try resolution.runtimePackageNames ?? reachablePackageNames(
      from: manifest.requirements(),
      resolvedByName: resolvedByName,
      fixedLinks: try manifest.fixedLinks()
    )

    var runtime: [ComposerLockedPackage] = []
    var development: [ComposerLockedPackage] = []
    for resolved in resolution.packages {
      let package = resolved.package
      guard !package.name.isEmpty, !package.version.isEmpty else {
        throw ComposerLockGeneratorError.invalidResolvedPackage(package.name)
      }
      var locked = try ComposerLockedPackage(
        name: package.name,
        version: package.version,
        fields: composerLockFields(package.fields)
      )
      let composerOrdered = Set([
        "/source", "/dist", "/require", "/conflict", "/provide", "/replace", "/require-dev", "/suggest",
      ])
      locked.jsonKeyOrders = package.jsonKeyOrders.filter {
        !$0.key.isEmpty && !composerOrdered.contains($0.key)
      }
      if runtimeNames.contains(package.name) {
        runtime.append(locked)
      } else {
        development.append(locked)
      }
    }

    let runtimeRequirements = try manifest.requirements()
    let developmentRequirements = try manifest.requirements(in: .development)
    var fields: [String: JSONValue] = [
      "_readme": .array([
        .string("This file locks the dependencies of your project to a known state"),
        .string("Read more about it at https://getcomposer.org/doc/01-basic-usage.md#installing-dependencies"),
        .string("This file is @generated automatically"),
      ]),
      "aliases": .array(
        resolution.aliases.filter(\.declaredByRoot).map { alias in
          .object([
            "package": .string(alias.package),
            "version": .string(["dev-master", "dev-trunk", "dev-default"].contains(alias.version)
              ? "9999999-dev" : alias.version),
            "alias": .string(alias.alias),
            "alias_normalized": .string(alias.normalizedAlias),
          ])
        }
      ),
      "minimum-stability": .string(manifest.minimumStability ?? "stable"),
      "stability-flags": .object(
        stabilityFlags(
          in: runtimeRequirements.merging(developmentRequirements) { first, _ in first },
          minimum: manifest.minimumStability ?? "stable"
        )
      ),
      "prefer-stable": .bool(manifest.preferStable ?? false),
      "prefer-lowest": .bool(false),
      "platform": .object(platformRequirements(in: runtimeRequirements)),
      "platform-dev": .object(platformRequirements(in: developmentRequirements)),
      "plugin-api-version": .string(pluginAPIVersion),
    ]

    if case .object(let config)? = manifest["config"], let platform = config["platform"],
      platform != .null, platform != .object([:]), platform != .array([])
    {
      fields["platform-overrides"] = platform
    }

    var lockFile = try ComposerLockFile(
      contentHash: ComposerContentHash.compute(from: manifestData),
      packages: runtime,
      developmentPackages: development,
      fields: fields
    )
    let runtimeOrder = try manifest.orderedRequirements(in: .runtime).map(\.0)
    let developmentOrder = try manifest.orderedRequirements(in: .development).map(\.0)
    lockFile.orderKeys(runtimeOrder, for: "platform")
    lockFile.orderKeys(developmentOrder, for: "platform-dev")
    lockFile.orderKeys(runtimeOrder + developmentOrder.filter { !runtimeOrder.contains($0) }, for: "stability-flags")
    lockFile.orderKeys(manifest.jsonKeys(at: "/config/platform"), for: "platform-overrides")
    if let existingLock {
      try lockFile.preserveJSONKeyOrder(from: existingLock)
    }
    return lockFile
  }

  private func composerLockFields(
    _ source: [String: JSONValue]
  ) -> [String: JSONValue] {
    let allowed = Set([
      "name", "version", "target-dir", "source", "dist",
      "require", "conflict", "provide", "replace", "require-dev", "suggest", "time",
      "published-time",
      "default-branch", "bin", "type", "extra", "autoload", "autoload-dev",
      "notification-url", "include-path", "php-ext", "archive", "scripts", "license",
      "authors", "description", "homepage", "keywords", "repositories", "support",
      "funding", "abandoned", "transport-options",
    ])
    var fields = source.reduce(into: [String: JSONValue]()) { result, item in
      guard allowed.contains(item.key) else { return }
      guard item.value != .null else { return }
      if case .array(let values) = item.value, values.isEmpty { return }
      if case .object(let values) = item.value, values.isEmpty { return }
      if item.key == "homepage", item.value.stringValue?.isEmpty == true { return }
      result[item.key] = item.value
    }
    for key in ["source", "dist"] {
      if case .object(var location)? = fields[key] {
        location = location.filter { $0.value != .null }
        fields[key] = location.isEmpty ? nil : .object(location)
      }
    }
    if case .array(let keywords)? = fields["keywords"],
      keywords.allSatisfy({ $0.stringValue != nil })
    {
      fields["keywords"] = .array(
        keywords.sorted { $0.stringValue! < $1.stringValue! }
      )
    }
    if case .object(var options)? = fields["transport-options"] {
      // The native downloader never uses repository-provided HTTP headers.
      // Avoid copying potentially sensitive values into tracked project files.
      if case .object(var http)? = options["http"] {
        http.removeValue(forKey: "header")
        options["http"] = http.isEmpty ? nil : .object(http)
      }
      options.removeValue(forKey: "prevent_url_access_callable")
      options.removeValue(forKey: "prevent_ip_access_callable")
      fields["transport-options"] = options.isEmpty ? nil : .object(options)
    }
    return fields
  }

  private func reachablePackageNames(
    from rootRequirements: [String: String],
    resolvedByName: [String: ComposerRepositoryPackage],
    fixedLinks: [String: ComposerConstraint]
  ) throws -> Set<String> {
    var reachable = Set<String>()
    var pending = rootRequirements.sorted { $0.key > $1.key }

    while let (requiredName, requirement) = pending.popLast() {
      if ComposerPlatformPackage.isPlatformName(requiredName) { continue }
      if let fixed = fixedLinks[requiredName],
        try ComposerConstraint.parse(requirement).overlaps(fixed)
      {
        continue
      }
      let package: ComposerRepositoryPackage
      if let direct = resolvedByName[requiredName] {
        package = direct
      } else if let provider = resolvedByName.values.sorted(by: { $0.name < $1.name }).first(
        where: {
          ((try? $0.provides()) ?? [:])[requiredName] != nil
            || ((try? $0.replaces()) ?? [:])[requiredName] != nil
        })
      {
        package = provider
      } else {
        throw ComposerLockGeneratorError.resolvedPackageMissing(requiredName)
      }
      guard reachable.insert(package.name).inserted else {
        continue
      }
      pending.append(contentsOf: try package.requirements().sorted { $0.key > $1.key })
    }
    return reachable
  }

  private func platformRequirements(in requirements: [String: String]) -> [String: JSONValue] {
    return requirements.reduce(into: [:]) { result, requirement in
      if ComposerPlatformPackage.isPlatformName(requirement.key) {
        result[requirement.key] = .string(requirement.value)
      }
    }
  }

  private func stabilityFlags(in requirements: [String: String], minimum: String) -> [String: JSONValue] {
    let minimumStability = (try? ComposerDependencyResolver.parseStability(minimum)) ?? .stable
    return requirements.reduce(into: [:]) { result, requirement in
      guard let stability = ComposerDependencyResolver.stabilityFlag(in: requirement.value),
        requirement.value.contains("@") || stability <= minimumStability
      else {
        return
      }
      result[requirement.key] = .number(Double((ComposerStability.stable.rawValue - stability.rawValue) * 5))
    }
  }
}
