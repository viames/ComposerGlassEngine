#!/usr/bin/env bash
set -euo pipefail

if [[ $# != 1 || ! -x "$1" ]]; then
    printf 'Usage: %s /absolute/path/to/composer-glass-engine-probe\n' "$0" >&2
    exit 64
fi

readonly PROBE="$1"
readonly WORK="$(mktemp -d "${TMPDIR:-/tmp}/composerglass-parity.XXXXXX")"
export COMPOSER_HOME="$WORK/composer-home"
export COMPOSER_ROOT_VERSION=1.0.0
readonly -a CLI=(composer --no-plugins --no-scripts --no-ansi --no-interaction)

if [[ "$("${CLI[@]}" --version | head -n 1)" != "Composer version 2.11.3 "* ]]; then
    printf 'This comparison requires Composer 2.11.3.\n' >&2
    exit 69
fi

printf 'Comparison files: %s\n' "$WORK"
mkdir "$WORK/platform"
"${CLI[@]}" --working-dir="$WORK/platform" show --platform --format=json > "$WORK/platform.json"

compare_update() {
    local directory="$1" fixture="$2" action="$3"
    local cli_status=0 native_status=0
    shift 3
    mkdir "$directory"
    cp "$fixture"/composer.{json,lock} "$directory/"

    "${CLI[@]}" --working-dir="$directory" update --no-install "$@" \
        > "$directory/cli.log" 2>&1 || cli_status=$?
    "$PROBE" "$action" "$fixture" "$WORK/native-state" "$@" --dry-run \
        --platform-profile="$WORK/platform.json" --lock-output="$directory/native.lock" \
        > "$directory/native.log" 2>&1 || native_status=$?
    [[ "$cli_status" == "$native_status" ]]
    if [[ "$cli_status" == 0 ]]; then
        cmp "$directory/composer.lock" "$directory/native.lock"
    else
        [[ "$cli_status" == 2 ]]
        grep -q 'affected by security advisories' "$directory/cli.log"
        grep -q 'blockedByPolicy("advisories")' "$directory/native.log"
        cmp "$directory/composer.lock" "$fixture/composer.lock"
    fi
}

compare_audit() {
    local fixture="$1"
    local cli_status=0 native_status=0
    "${CLI[@]}" --working-dir="$fixture" audit --locked --format=json \
        > "$fixture/cli-audit.json" 2> "$fixture/cli-audit.log" || cli_status=$?
    "$PROBE" audit "$fixture" "$WORK/native-state" --locked \
        > "$fixture/native-audit.txt" 2> "$fixture/native-audit.log" || native_status=$?
    [[ "$cli_status" == "$native_status" ]]
    python3 - "$fixture" <<'PY'
import collections
import json
import pathlib
import sys

fixture = pathlib.Path(sys.argv[1])
report = json.loads((fixture / "cli-audit.json").read_text())
expected = collections.Counter()
for category in ("advisories", "ignored-advisories"):
    for package, advisories in (report.get(category) or {}).items():
        expected.update((category, package, advisory["advisoryId"]) for advisory in advisories)
expected.update(("abandoned", package, replacement or "")
                for package, replacement in (report.get("abandoned") or {}).items())
expected.update((item["listName"], package, item.get("id") or item.get("reason") or "")
                for package, items in (report.get("filter") or {}).items() for item in items)
expected.update(("cooldown", package, "") for package in (report.get("cooldown") or {}))
actual = collections.Counter(tuple(line.split("\t")) for line in
                             (fixture / "native-audit.txt").read_text().splitlines())
if actual != expected:
    raise SystemExit(f"Audit differs. Missing {expected - actual}. Extra {actual - expected}.")
print(f"audit entries: {sum(actual.values())}")
PY
}

while read -r name repository tag selected; do
    fixture="$WORK/$name"
    mkdir "$fixture"
    for filename in composer.json composer.lock; do
        curl --fail --silent --show-error --location \
            "https://raw.githubusercontent.com/$repository/$tag/$filename" -o "$fixture/$filename"
    done
    compare_update "$WORK/$name-update" "$fixture" update
    if [[ "$selected" != "-" ]]; then
        compare_update "$WORK/$name-selected" "$fixture" update-selected "$selected" --with-dependencies
    fi
    printf '%s %s. Update comparisons passed. ' "$name" "$tag"
    compare_audit "$fixture"
done <<'PROJECTS'
FreshRSS FreshRSS/FreshRSS 1.28.0 phpstan/phpstan
BookStack BookStackApp/BookStack v25.11 aws/aws-sdk-php
SymfonyDemo symfony/demo v2.9.0 symfony/console
Wallabag wallabag/wallabag 2.6.13 -
PROJECTS
