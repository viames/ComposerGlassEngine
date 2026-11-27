# Changelog

All notable changes to ComposerGlass Engine are documented in this file.

The project follows Semantic Versioning. During the `0.x` series, minor
versions may contain source-breaking API improvements.

## Unreleased

### Changed

- Match Composer audit scopes for installed and locked dependencies,
  including direct dependencies and the runtime graph. Emit Composer audit
  JSON with policy findings, ignored advisory reasons, and normalized dates.
- Match selective-update wildcard handling and warnings for unmatched package
  names. Audit installed versions after successful native updates.
- Compare maintenance and inspection commands against Composer 2.11.3 on
  FreshRSS, BookStack, and Symfony Demo. Match installed package text and JSON
  output and report publish, lockfile, and strict validation results.
- Infer the autoload development mode from the last install, preserve byte
  sequences in legacy PHP class names, and filter optimized classmaps by
  PSR-0/4 while reporting project mapping violations.
- Match Composer's install, require, and remove lockfile and exit behavior on
  FreshRSS, BookStack, and Symfony Demo. Preserve pinned transitive packages
  during require and report removals retained by another dependency.
- Install compatible stale lockfiles with a warning and reject missing
  requirements or platform conflicts before modifying vendor. Support
  Composer-relative autoload paths and legacy encodings in PHP classmaps.
- Publish cached ZIP archives and their integrity digests together so
  concurrent installations can safely share the cache.
- Resolve package rules with a native SAT solver using watched literals,
  learned clauses, and nonchronological backtracking. Compare complex
  package graphs with Composer 2.11.3 and check complete lockfile bytes.
- Re-solve the selected packages for runtime-only requirements to classify
  lockfile sections, including graphs with multiple virtual providers.

- Apply project advisory, malware, abandonment, cooldown, and custom HTTPS
  policies during native resolution, install, and audit according to scope.
- Honor fixed root links, named branches, explicit aliases, and transitive
  unlocks while keeping unselected root packages locked.
- Preserve Composer's nested metadata order and omit null archive attributes.
  Add a live parity harness covering four public projects.

- Advanced the behavioral reference to Composer `2.11.3` and its plugin API
  to `2.11.0`. Lock generation includes publication timestamps and hashes
  project policy settings, with a byte-for-byte reference fixture from Composer.
- Partial updates, require, and remove preserve locked versions outside the
  operation's package scope. Show, outdated, and audit read installed package
  metadata. Outdated respects the target platform and dependency cooldown.
- ZIP extraction recognizes operating system metadata around archive roots.
  Binary proxy generation validates paths and interpreter declarations.

- `composer.lock` generation now matches official Composer serialization byte
  for byte for the supported feature set, including key escaping, package and
  nested attribute order, exact field presence, keyword sorting, whitespace,
  and the trailing newline. Existing official nested key order is preserved
  during regeneration to prevent format-only Git diffs.

## 0.2.0 — 2026-09-25

### Added

- A versioned Composer `2.10.3` upstream baseline, public Swift metadata,
  machine-readable compatibility manifest, and future-release comparison tool.
- Asynchronous, HTTPS-only ZIP distribution downloads based on `URLSession`.
- Persistent archive caching with SHA-256 validation before reuse.
- Composer SHA-1 verification when repository metadata supplies a checksum.
- Configurable archive-size limits enforced while downloading and before
  caching.
- Typed distribution metadata for archive type, reference, and checksum.
- Native extraction for stored and DEFLATE ZIP entries with CRC-32 validation.
- ZIP preflight protections against path traversal, symbolic links, duplicate
  paths, file/directory collisions, encrypted entries, and expansion bombs.
- Automatic extraction rollback and detection of a single package root.
- Deterministic materialization of complete new vendor trees from resolved
  packages.
- Composer-style `vendor/composer/installed.json` metadata and executable-bit
  preservation.
- Full new-vendor rollback when any package download or extraction fails.

### Changed

- Native transaction state, staging directories, and backups now live in
  ComposerGlass's Application Support directory instead of managed projects.
- Legacy `.composerglass-engine` directories are migrated automatically while
  preserving interrupted-operation recovery and rollback journal paths.

### Security

- Verified binary proxy generation against Composer 2.10.3's package-bin
  symlink escape advisory; the native engine rejects symbolic links before
  creating executable proxies.

## 0.1.0 — 2026-08-27

### Added

- A dependency-free Swift library product for macOS 14 and later.
- Structure-preserving `composer.json` decoding and encoding.
- Typed root requirement inspection and mutation.
- Numeric Composer version parsing and stability ordering.
- Exact, comparison, caret, tilde, wildcard, hyphen, AND, and OR constraints.
- Structure-preserving `composer.lock` decoding and deterministic encoding.
- Locked-package sorting, required-field validation, and duplicate detection.
- Composer-compatible `content-hash` generation and lock freshness checks.
- An asynchronous, HTTPS-only Composer 2 repository client.
- Regular and minified `p2` metadata, filtering, conditional requests, and
  in-memory fallback.
- Deterministic highest-compatible dependency resolution with transitive
  requirements and cycle-safe backtracking.
- Platform-package validation, stability policies, and structured resolution
  failures.
- Security policy, contribution guide, compatibility matrix, and Italian
  documentation.
