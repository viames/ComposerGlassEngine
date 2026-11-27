import ComposerGlassEngine
import Foundation

@main
struct ComposerGlassEngineProbe {
  static func main() async {
    do { try await run() }
    catch {
      FileHandle.standardError.write(Data((String(describing: error) + "\n").utf8))
      exit(ComposerNativeExitCode.forError(error))
    }
  }

  private static func run() async throws {
    let arguments = Array(CommandLine.arguments.dropFirst())
    guard arguments.count >= 3 else {
      throw ProbeError.usage
    }

    let command = arguments[0]
    let projectURL = URL(fileURLWithPath: arguments[1], isDirectory: true)
    let lockURL = projectURL.appendingPathComponent("composer.lock")
    let workingURL = URL(fileURLWithPath: arguments[2], isDirectory: true)
    let includeDevelopmentPackages = !arguments.contains("--no-dev")
    let parameters = arguments.dropFirst(3).filter { !$0.hasPrefix("--") }
    let stateStorage = ComposerNativeStateStorage(
      rootDirectoryURL: workingURL.appendingPathComponent("state", isDirectory: true)
    )

    switch command {
    case "install" where FileManager.default.fileExists(atPath: lockURL.path):
      let installer = try ComposerNativeInstaller(
        cacheDirectoryURL: workingURL.appendingPathComponent("cache", isDirectory: true),
        stateStorage: stateStorage,
        policyRepository: repository(in: workingURL)
      )
      let result = try await installer.install(
        projectDirectoryURL: projectURL,
        options: ComposerNativeInstallOptions(
          includeDevelopmentPackages: includeDevelopmentPackages,
          requireFreshLockFile: false
        ),
        platform: ComposerResolutionPlatform(packages: platformPackages(in: arguments))
      ) { event in
        if arguments.contains("--trace-resolution") {
          FileHandle.standardError.write(Data((String(describing: event) + "\n").utf8))
        }
      }
      print("installed=\(result.installedPackages.count)")
      print("autoloaded=\(result.generatedAutoload.packageCount)")
      print("binaries=\(result.generatedBinaries.count)")
      print("skipped-scripts=\(result.skippedScriptNames.count)")
      print("skipped-plugins=\(result.skippedPluginNames.count)")

    case "dump-autoload":
      let maintenance = ComposerNativeMaintenance(stateStorage: stateStorage)
      let result = try await maintenance.dumpAutoload(
        projectDirectoryURL: projectURL,
        includeDevelopmentAutoload: arguments.contains("--dev") ? true : (includeDevelopmentPackages ? nil : false),
        optimize: arguments.contains("--optimize") || arguments.contains("-o"),
        authoritative: arguments.contains("--classmap-authoritative") || arguments.contains("-a"),
        strictPSR: arguments.contains("--strict-psr")
      )
      if result.missingDependencies {
        writeError("Not all dependencies are installed. Make sure to run a \"composer install\" to install missing dependencies\n")
      }
      let flavor = result.autoload.authoritative ? "optimized autoload files (authoritative)"
        : (result.autoload.optimized ? "optimized autoload files" : "autoload files")
      print("Generating " + flavor)
      for violation in result.autoload.psrViolations {
        writeError("Class \(violation.className) located in \(violation.path) does not comply with \(violation.standard) autoloading standard (rule: \(violation.prefix) => \(violation.directory)). Skipping.\n")
      }
      let classes = result.autoload.optimized ? " containing \(result.autoload.classmapCount) classes" : ""
      print("Generated " + flavor + classes)
      exit(result.exitCode)

    case "validate":
      let manifestURL = projectURL.appendingPathComponent("composer.json")
      guard FileManager.default.isReadableFile(atPath: manifestURL.path) else {
        let detail = FileManager.default.fileExists(atPath: manifestURL.path) ? "not readable" : "not found"
        writeError("./composer.json \(detail).\n")
        exit(3)
      }
      let inspector = ComposerNativeInspector(source: try repository(in: workingURL))
      let result = try await inspector.validate(
        projectDirectoryURL: projectURL, checkPublish: !arguments.contains("--no-check-publish"),
        checkLock: !arguments.contains("--no-check-lock"), checkVersion: !arguments.contains("--no-check-version"),
        forceCheckLock: arguments.contains("--check-lock")
      )
      printValidation(result)
      exit(result.exitCode(strict: arguments.contains("--strict")))

    case "install", "update", "update-selected", "require", "remove", "show", "outdated", "audit":
      let repository = try repository(in: workingURL)
      let manifest = try ComposerManifest.decode(
        from: Data(contentsOf: projectURL.appendingPathComponent("composer.json"))
      )
      var platformPackages = try platformPackages(in: arguments)
      if case .object(let config)? = manifest["config"],
        case .object(let platform)? = config["platform"]
      {
        for (name, value) in platform {
          if let version = value.stringValue {
            platformPackages[name] = version
          } else if value.boolValue == false {
            platformPackages.removeValue(forKey: name)
          }
        }
      }
      let platform = try ComposerResolutionPlatform(packages: platformPackages)
      let inspector = ComposerNativeInspector(source: repository)
      switch command {
      case "show":
        let packages = try await inspector.show(projectDirectoryURL: projectURL)
        if packages.isEmpty, try await inspector.hasNonPlatformRequirements(projectDirectoryURL: projectURL) {
          writeError("No dependencies installed. Try running composer install or update.\n")
        }
        if arguments.contains("--format=json") {
          FileHandle.standardOutput.write(ComposerNativeInspectionOutput.showJSON(packages))
        } else {
          print(ComposerNativeInspectionOutput.showText(packages, width: terminalWidth), terminator: "")
        }
        return
      case "outdated":
        let installed = try await inspector.show(projectDirectoryURL: projectURL)
        if installed.isEmpty, try await inspector.hasNonPlatformRequirements(projectDirectoryURL: projectURL) {
          writeError("No dependencies installed. Try running composer install or update.\n")
        }
        let packages = try await inspector.outdated(projectDirectoryURL: projectURL, platform: platform)
        if arguments.contains("--format=json") {
          FileHandle.standardOutput.write(
            ComposerNativeInspectionOutput.outdatedJSON(packages, hadInstalledPackages: !installed.isEmpty)
          )
        } else if !installed.isEmpty {
          if !packages.isEmpty {
            writeError("Legend:\n! patch or minor release available - update recommended\n~ major release available - update possible\n")
          }
          for (direct, title) in [
            (true, "Direct dependencies required in composer.json:"),
            (false, "Transitive dependencies not required in composer.json:"),
          ] {
            writeError("\n" + title + "\n")
            let rows = ComposerNativeInspectionOutput.outdatedText(packages, direct: direct, width: terminalWidth)
            if rows.isEmpty { writeError("Everything up to date\n") }
            else { print(rows, terminator: "") }
          }
        }
        exit(arguments.contains("--strict") && !packages.isEmpty ? 1 : 0)
      case "audit":
        let audit = try await ComposerSecurityAdvisoryClient(policyRepository: repository).auditInstalled(
          projectDirectoryURL: projectURL, locked: arguments.contains("--locked"),
          includeDevelopmentPackages: includeDevelopmentPackages,
          directOnly: arguments.contains("--direct") || arguments.contains("-D")
        )
        switch audit.status {
        case .missingPackages:
          writeError("No installed packages found. Please run \"composer install\" before running \"audit\" or pass \"--locked\" to audit the lock file.\n")
        case .noPackages: writeError("No packages - skipping audit.\n")
        case .noDirectPackages: writeError("No direct dependencies - skipping audit.\n")
        case .completed:
          if !audit.policiesEnabled {
            writeError("Dependency policies are disabled (via the \"policy\" config or COMPOSER_POLICY env var), so the audit does not check anything.\n")
          }
          if arguments.contains("--format=json"), let output = ComposerNativeAuditOutput.json(audit) {
            FileHandle.standardOutput.write(output)
          } else {
            for advisory in audit.advisories { print("advisories\t\(advisory.packageName)\t\(advisory.advisoryID)") }
            for advisory in audit.ignoredAdvisories { print("ignored-advisories\t\(advisory.packageName)\t\(advisory.advisoryID)") }
            for finding in audit.findings {
              print("\(finding.policy)\t\(finding.package)\t\(finding.identifier ?? finding.detail ?? "")")
            }
          }
        }
        exit(audit.exitCode)
      default:
        break
      }

      let operation: ComposerNativeDependencyOperation
      switch command {
      case "update-selected":
        guard !parameters.isEmpty else { throw ProbeError.usage }
        operation = .updateSelected(
          packages: parameters,
          withDependencies: arguments.contains("--with-dependencies")
        )
      case "require":
        guard parameters.count == 1, let requirement = parameters.first else { throw ProbeError.usage }
        let parts = requirement.split(separator: ":", maxSplits: 1)
        guard let package = parts.first else { throw ProbeError.usage }
        operation = .require(
          package: String(package),
          constraint: parts.dropFirst().first.map(String.init),
          development: arguments.contains("--dev")
        )
      case "remove":
        guard parameters.count == 1, let package = parameters.first else { throw ProbeError.usage }
        operation = .remove(package: package, development: arguments.contains("--dev"))
      default:
        operation = .updateAll
      }
      let installer = try ComposerNativeInstaller(
        cacheDirectoryURL: workingURL.appendingPathComponent("cache", isDirectory: true),
        stateStorage: stateStorage,
        policyRepository: repository
      )
      let manager = ComposerNativeDependencyManager(
        source: arguments.contains("--inline-fixture") ? try InlineFixtureSource(manifest) : repository,
        platform: platform,
        installer: installer,
        stateStorage: stateStorage
      )
      let trace = arguments.contains("--trace-resolution")
      let printUpdateAudit = option("audit-format", in: arguments) == "json"
        && !arguments.contains("--no-audit") && ["update", "update-selected"].contains(command)
      let result = try await manager.perform(
        operation, in: projectURL, dryRun: arguments.contains("--dry-run"),
        includeDevelopmentPackages: ["require", "remove"].contains(command)
          ? !arguments.contains("--update-no-dev") : includeDevelopmentPackages,
        auditAfterUpdate: printUpdateAudit
      ) { event in
        if case .updateSelectionUnmatched(let pattern, let platformOnly) = event {
          if platformOnly {
            writeError("Pattern \"\(pattern)\" listed for update matches platform packages, but these cannot be updated by Composer.\n")
          } else if pattern.contains("*") {
            writeError("Pattern \"\(pattern)\" listed for update does not match any locked packages.\n")
          } else {
            writeError("Package \"\(pattern)\" listed for update is not locked.\n")
          }
        }
        if printUpdateAudit {
          switch event {
          case .postUpdateAudit(let audit):
            if let output = ComposerNativeAuditOutput.json(audit) {
              FileHandle.standardOutput.write(output)
            } else {
              writeError("No installed packages - skipping audit.\n")
            }
          case .postUpdateAuditUnavailable:
            writeError("Failed to audit installed packages.\n")
          default: break
          }
        }
        if trace {
          FileHandle.standardError.write(Data((String(describing: event) + "\n").utf8))
        }
      }
      if let lockPath = option("lock-output", in: arguments) {
        try result.lockFile.encoded().write(to: URL(fileURLWithPath: lockPath), options: .atomic)
      }
      if !printUpdateAudit {
        print("updated=\(try result.lockFile.packages().count + result.lockFile.packages(in: .development).count)")
        print("installed=\(result.installResult?.installedPackages.count ?? 0)")
      }
      if let package = result.retainedRemoval { print("retained-removal=\(package)") }
      exit(result.exitCode)

    default:
      throw ProbeError.unknownCommand(command)
    }
  }

  private static var terminalWidth: Int {
    ProcessInfo.processInfo.environment["COLUMNS"].flatMap(Int.init) ?? 80
  }

  private static func writeError(_ text: String) {
    FileHandle.standardError.write(Data(text.utf8))
  }

  private static func printValidation(_ result: ComposerNativeValidationResult) {
    let general = result.errors.filter { !result.lockErrors.contains($0) && !result.publishErrors.contains($0) }
    if !general.isEmpty {
      writeError("./composer.json is invalid, the following errors/warnings were found:\n")
    } else if !result.publishErrors.isEmpty {
      writeError("./composer.json is valid for simple usage with Composer but has\nstrict errors that make it unable to be published as a package\n")
    } else if !result.warnings.isEmpty {
      writeError("./composer.json is valid, but with a few warnings\n")
    } else if !result.lockErrors.isEmpty {
      print("./composer.json is valid but your composer.lock has some errors")
    } else if !result.lockWarnings.isEmpty {
      print("./composer.json is valid but your composer.lock has some warnings")
    } else {
      print("./composer.json is valid")
    }
    if general.isEmpty && (!result.publishErrors.isEmpty || !result.warnings.isEmpty) {
      writeError("See https://getcomposer.org/doc/04-schema.md for details on the schema\n")
    }
    for (title, issues) in [
      ("General errors", general), ("Publish errors", result.publishErrors),
      ("Lock file errors", result.lockErrors), ("General warnings", result.warnings),
      ("Lock file warnings", result.lockWarnings),
    ] where !issues.isEmpty {
      writeError("# " + title + "\n")
      for issue in issues { writeError("- " + validationMessage(issue) + "\n") }
      if issues.contains(where: { $0.code == .missingLockedRequirement }) {
        writeError("This usually happens when composer files are incorrectly merged or the composer.json file is manually edited.\n")
        writeError("Read more about correctly resolving merge conflicts https://getcomposer.org/doc/articles/resolving-merge-conflicts.md\n")
        writeError("and prefer using the \"require\" command over editing the composer.json file directly https://getcomposer.org/doc/03-cli.md#require--r\n")
      }
    }
  }

  private static func validationMessage(_ issue: ComposerValidationIssue) -> String {
    switch issue.code {
    case .missingPackageName: return "name : The property name is required"
    case .missingDescription: return "description : The property description is required"
    case .missingLicense:
      return "No license specified, it is recommended to do so. For closed-source software you may use \"proprietary\" as license."
    case .deprecatedLicense:
      let license = issue.value ?? ""
      let alternative = license.hasSuffix("+")
        ? "\"\(license.dropLast())-or-later\"" : "\"\(license)-only\" or \"\(license)-or-later\""
      return "License \"\(license)\" is a deprecated SPDX license identifier, use \(alternative) instead"
    case .explicitVersion:
      return "The version field is present, it is recommended to leave it out if the package is published on Packagist."
    case .duplicateRuntimeAndDevelopmentRequirement:
      let names = issue.package ?? ""
      return names + (names.contains(", ") ? " are" : " is") + " required both in require and require-dev, this can lead to unexpected behavior"
    case .lockFileStale:
      return "The lock file is not up to date with the latest changes in composer.json, it is recommended that you run `composer update` or `composer update <package name>`."
    case .missingLockedRequirement:
      let scope = issue.field == "development" ? " (in require-dev)" : ""
      let subject = "Required\(scope) package \"\(issue.package ?? "")\""
      if let version = issue.value {
        return subject + " is in the lock file as \"\(version)\" but that does not satisfy your constraint \"\(issue.constraint ?? "")\"."
      }
      return subject + " is not present in the lock file."
    case .invalidConstraint:
      return "\(issue.package ?? "") : invalid version constraint \(issue.value ?? "")"
    case .invalidPackageName:
      return "\(issue.field ?? "name") : Invalid package name \(issue.package ?? issue.value ?? "")"
    case .lockFileMissing, .unsupportedComposerPlugin:
      return issue.code.rawValue
    }
  }

  private static func repository(in workingURL: URL) throws -> ComposerRepositoryClient {
    try ComposerRepositoryClient(
      repositoryURL: URL(string: "https://repo.packagist.org")!,
      metadataCacheValidityInterval: 300,
      cacheDirectoryURL: workingURL.appendingPathComponent("repository-metadata", isDirectory: true)
    )
  }

  private static func platformPackages(in arguments: [String]) throws -> [String: String] {
    var versions = [
      "composer": ComposerUpstreamPlatformVersions.composer,
      "composer-plugin-api": ComposerUpstreamPlatformVersions.pluginAPI,
      "composer-runtime-api": ComposerUpstreamPlatformVersions.runtimeAPI,
    ]
    if let profilePath = option("platform-profile", in: arguments) {
      let data = try Data(contentsOf: URL(fileURLWithPath: profilePath))
      let profile = try JSONDecoder().decode(PlatformProfile.self, from: data)
      for package in profile.platform where ComposerPlatformPackage.isPlatformName(package.name) {
        versions[package.name] = package.version
      }
    } else {
      versions["php"] = "8.5.2"
    }
    return versions
  }

  private static func option(_ name: String, in arguments: [String]) -> String? {
    let prefix = "--" + name + "="
    return arguments.first { $0.hasPrefix(prefix) }.map { String($0.dropFirst(prefix.count)) }
  }
}

private struct PlatformProfile: Decodable {
  struct Package: Decodable {
    let name: String
    let version: String
  }

  let platform: [Package]
}

/// Controlled offline input for differential tests against Composer package repositories.
private struct InlineFixtureSource: ComposerPackageSource {
  let candidates: [String: [ComposerRepositoryPackage]]

  init(_ manifest: ComposerManifest) throws {
    let repositories = manifest["repositories"]?.arrayValue ?? []
    var versions: [ComposerRepositoryPackage] = []
    for repository in repositories {
      guard repository.objectValue?["type"]?.stringValue == "package",
        let value = repository.objectValue?["package"]
      else { continue }
      for entry in value.arrayValue ?? [value] {
        guard let fields = entry.objectValue, let name = fields["name"]?.stringValue,
          let version = fields["version"]?.stringValue
        else { throw ProbeError.usage }
        let requires = fields["require"]?.objectValue?.compactMapValues(\.stringValue) ?? [:]
        versions.append(try ComposerRepositoryPackage(
          name: name, version: version, normalizedVersion: fields["version_normalized"]?.stringValue,
          requirements: requires, additionalFields: fields
        ))
      }
    }
    candidates = Dictionary(grouping: versions, by: \.name)
  }

  func packages(
    named packageName: String, includeDevelopmentVersions: Bool
  ) async throws -> [ComposerRepositoryPackage] {
    candidates[packageName] ?? []
  }
}

private enum ProbeError: LocalizedError {
  case usage
  case unknownCommand(String)

  var errorDescription: String? {
    switch self {
    case .usage:
      return "Usage: composer-glass-engine-probe <install|dump-autoload|update|update-selected|require|remove|show|outdated|audit|validate> <project> <working-directory> [packages] [options]"
    case .unknownCommand(let command):
      return "Unknown command: \(command)"
    }
  }
}
