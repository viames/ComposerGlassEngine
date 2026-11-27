import Foundation

public enum ComposerNativeExitCode {
  public static func forError(_ error: any Error) -> Int32 {
    if error is CancellationError { return 130 }
    if case ComposerDependencyResolverError.resolutionFailed = error { return 2 }
    if case ComposerPolicyError.blockedPackage = error { return 2 }
    if case ComposerNativeDependencyError.composerLockMissing = error { return 3 }
    if case ComposerNativeInspectorError.validationFileUnreadable = error { return 3 }
    switch error {
    case ComposerNativeInstallError.staleLockFile,
      ComposerNativeInstallError.conflictedLockFile,
      ComposerNativeInstallError.missingLockedRequirement:
      return 4
    default:
      return 1
    }
  }
}
