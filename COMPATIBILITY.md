# Compatibility

ComposerGlass Engine uses semantic versioning for its own API. Until version
`1.0.0`, source compatibility may change between minor releases.

The current behavioral reference is Composer `2.11.3`, tag `2.11.3`, commit
`e4a580d4d41edb0eb5a470f441c9780ba49df75f`. The reference is versioned in
`COMPOSER-UPSTREAM.json` and exposed by `ComposerUpstreamReference.current`.
See `COMPOSER-UPSTREAM.md` for the required comparison workflow.

## Normative `composer.lock` serialization contract

Within the supported feature set, an unchanged resolved dependency state must
produce no `composer.lock` Git diff when switching between ComposerGlass Engine
and the official baseline release. The complete serialized bytes are part of
the compatibility surface; decoded JSON equality alone is not sufficient.

The contract covers:

- whitespace, indentation, and the final newline;
- escaping of keys and values, including slashes and Unicode;
- root, package, and nested object field order;
- array order; and
- exact attribute inclusion or omission.

A format-only diff is a regression. Serialization changes require focused
fixtures and a realistic official lockfile fixture that compare complete
generated `Data` byte for byte. When the baseline changes, review Composer's
lockfile dumper and JSON writer before regenerating those fixtures.

## Implemented

| Area | Status |
| --- | --- |
| `composer.json` JSON preservation | Implemented |
| Root requirement access and mutation | Implemented |
| `composer.lock` byte-for-byte official serialization parity | Implemented |
| Locked package inspection and deterministic ordering | Implemented |
| Required lock field and duplicate validation | Implemented |
| Composer-compatible `content-hash` | Implemented |
| Manifest/lock freshness checks | Implemented |
| Numeric Composer versions | Implemented |
| Stability ordering | Implemented |
| Exact and comparison constraints | Implemented |
| Caret and tilde constraints | Implemented |
| Wildcard and hyphen constraints | Implemented |
| AND and OR constraint groups | Implemented |
| Composer 2 `packages.json` and `metadata-url` | Implemented |
| Composer 2 `p2` package metadata | Implemented |
| `composer/2.0` metadata expansion | Implemented |
| `available-packages` and wildcard filtering | Implemented |
| `Last-Modified` revalidation and in-memory fallback | Implemented |
| Concurrent loading and persistent repository metadata cache | Implemented |
| HTTPS-only native repository transport | Implemented |
| Numeric root and transitive `require` resolution | Implemented |
| SAT clauses, watched-literal propagation, conflict learning and nonchronological backtracking | Implemented |
| Composer root and reachable-rule decision order, candidate preferences, and provider minimization | Implemented |
| Runtime-only SAT pass over the selected packages for lockfile partitioning | Implemented |
| Branch aliases and development branch resolution | Implemented |
| `conflict`, `replace`, `provide`, and provided virtual packages | Implemented |
| Platform-package requirement validation | Implemented |
| `minimum-stability`, root stability flags, and `prefer-stable` | Implemented |
| Structured dependency-resolution problems | Implemented |
| HTTPS-only ZIP distribution download | Implemented |
| Composer SHA-1 and local SHA-256 archive verification | Implemented |
| Persistent verified package archive cache | Implemented |
| Configurable in-flight archive-size limit | Implemented |
| Stored and DEFLATE ZIP extraction | Implemented |
| CRC-32 validation and automatic extraction rollback | Implemented |
| ZIP path, symlink, collision, and expansion protection | Implemented |
| Deterministic new-vendor tree materialization | Implemented |
| `vendor/composer/installed.json` generation | Implemented |
| Failed new-vendor cleanup | Implemented |
| Transactional `vendor` activation, recovery, and rollback | Implemented |
| PSR-0, PSR-4, files, and classmap autoloading | Implemented |
| `vendor/bin` proxy generation | Implemented |
| Deterministic lock generation | Implemented |
| Native install from `composer.lock` | Implemented, including missing-root checks and target platform validation when a platform profile is supplied |
| Native update, selected update, `require`, and `remove` | Implemented |
| Project mutation backup, recovery, and rollback | Implemented |
| External transaction state and legacy project-state migration | Implemented |
| Native validate, show, and outdated inspection | Implemented |
| Packagist security advisory audit | Implemented |
| Project advisory blocking and audit, including legacy and scoped exceptions | Implemented |
| Abandoned packages, repository malware lists and HTTPS custom policy lists | Implemented |
| Publication cooldown and separate block/audit exceptions | Implemented |
| Locked package checks for install-scope security filters | Implemented |
| Fixed root provides/replacements and named branch resolution | Implemented |
| Transitive unlocks for partial updates, preserving unselected root requirements | Implemented |
| Native dump-autoload maintenance | Implemented |

## Planned

| Area | Status |
| --- | --- |
| Composer 1 provider/include repository protocol | Planned |
| Global Composer CLI configuration, terminal environment overrides and private repository authentication | Outside the native project-policy profile |

## Intentionally unsupported in the App Store profile

- Composer plugins
- Composer scripts and arbitrary project commands
- Executing downloaded PHP code
- `source` installations that require Git or another VCS executable
- `path` and `artifact` repositories
- Composer self-update

The compatibility target is Composer's documented file formats and observable
results for the supported feature set. Passing the package's tests does not yet
imply drop-in compatibility with Composer.

## Solver parity checks

Run `script/verify_sat_2_11_3.py` with the compiled engine probe and Composer
2.11.3. The harness compares complete lockfile bytes and rejection codes for
graphs with competing transitive choices, branch aliases, replacements, provider
ranges, cycles, and unsatisfiable constraints. Pass `--generated 150` to also
compare reproducible generated graphs. These checks cover the native package
model and do not exercise Composer's plugin hooks or external repository drivers.

Run `script/verify_composer_2_11_3.sh` with the compiled engine probe and
Composer 2.11.3. It fetches the published manifests and lockfiles for FreshRSS,
BookStack, Symfony Demo, and Wallabag into temporary directories. It compares
complete lockfile bytes for successful full and selected updates, checks
advisory rejection, and compares locked audit results and exit status.

Run `python3 script/verify_project_commands_2_11_3.py <engine-probe>` to
compare `install`, `require`, and `remove` on the tagged public source releases
of FreshRSS, BookStack, and Symfony Demo. The script compares lockfile bytes,
manifest values, installed package versions, and exit codes. It includes a
missing lockfile, a compatible stale lockfile, an incompatible target platform,
an unavailable package, and a removal that retains a transitive dependency.
Composer runs with plugins and scripts disabled and supplies its platform
profile to the native probe.

Run `python3 script/verify_inspection_2_11_3.py <engine-probe> <comparison-directory>`
with the directory printed by the project command comparison above. The
inspection script uses isolated copies of the installed public projects.
It compares generated autoload bytes, text and JSON stdout, stderr, and exit
codes for `dump-autoload`, `show`, `outdated`, and `validate`. The cases include
optimized and authoritative classmaps, strict validation, and stale installed
or lockfile metadata. The script also checks that the manifest, lockfile,
and installed package metadata remain byte-for-byte unchanged.

Run `python3 script/verify_audit_update_2_11_3.py <engine-probe> <comparison-directory>`
with that same project comparison directory. This script checks installed and
locked audits, including direct and production dependencies. It compares audit
JSON and exit codes, proposed lockfiles for full and selective updates,
and the saved lockfiles and installed versions from real updates. It also
checks advisory blocking on the published Wallabag lockfile.
