#!/usr/bin/env python3
"""Compare inspection commands on the public projects prepared by verify_project_commands_2_11_3.py."""

import argparse
from concurrent.futures import ThreadPoolExecutor
import json
import os
from pathlib import Path
import shutil
import subprocess
import tempfile


PROJECTS = ("FreshRSS", "BookStack", "SymfonyDemo")


def run(command, project, env, evidence, label):
    with (evidence / f"{label}.stdout").open("wb") as out, (evidence / f"{label}.stderr").open("wb") as err:
        return subprocess.run(command, cwd=project, env=env, stdout=out, stderr=err, timeout=420).returncode


def generated(project):
    paths = [project / "vendor/autoload.php"]
    directory = project / "vendor/composer"
    paths.extend(directory.glob("*.php"))
    paths.append(directory / "LICENSE")
    return {path.relative_to(project): path.read_bytes() for path in paths if path.is_file()}


def inputs(project):
    files = ("composer.json", "composer.lock", "vendor/composer/installed.json")
    return {name: (project / name).read_bytes() for name in files if (project / name).is_file()}


def verify(name, fixtures, probe, composer, env, work, platform):
    root = work / name
    root.mkdir()
    official = root / "composer"
    native = root / "swift"
    for path in (official, native):
        subprocess.run(["cp", "-cR", fixtures / name / "official", path], check=True)

    def compare(label, command, flags=(), expected=0, compare_files=False):
        evidence = root / label
        evidence.mkdir()
        before = [inputs(path) for path in (official, native)]
        native_command = [probe, command, native, work / "native-cache", f"--platform-profile={platform}", *flags]
        with ThreadPoolExecutor(2) as executor:
            a = executor.submit(run, [*composer, command, *flags], official, env, evidence, "composer")
            b = executor.submit(run, native_command, native, env, evidence, "swift")
            statuses = a.result(), b.result()
        if statuses != (expected, expected):
            raise AssertionError(f"{evidence}: exits {statuses}, expected {(expected, expected)}")
        for stream in ("stdout", "stderr"):
            first = (evidence / f"composer.{stream}").read_bytes()
            second = (evidence / f"swift.{stream}").read_bytes()
            if first != second:
                raise AssertionError(f"{evidence}: {stream} differs")
        if compare_files:
            a, b = generated(official), generated(native)
            differences = sorted(str(path) for path in a.keys() | b.keys() if a.get(path) != b.get(path))
            if differences:
                raise AssertionError(f"{evidence}: generated files differ: {', '.join(differences)}")
        if before != [inputs(path) for path in (official, native)]:
            raise AssertionError(f"{evidence}: manifest, lockfile, or installed metadata changed")
        print(f"{name} {label}: exit {expected}, output and files agree", flush=True)

    compare("dump-autoload", "dump-autoload", compare_files=True)
    compare("show-text", "show")
    compare("show-json", "show", ("--format=json",))
    compare("outdated-text", "outdated")
    compare("outdated-json", "outdated", ("--format=json",))
    compare("outdated-strict", "outdated", ("--format=json", "--strict"), expected=1)
    compare("validate", "validate")
    compare("validate-strict", "validate", ("--strict",), expected=1 if name == "FreshRSS" else 0)

    if name == "BookStack":
        compare("dump-autoload-strict-psr", "dump-autoload", ("--strict-psr",), expected=1, compare_files=True)
    if name == "SymfonyDemo":
        compare("dump-autoload-authoritative", "dump-autoload", ("--classmap-authoritative",), compare_files=True)
    if name == "FreshRSS":
        for path in (official, native):
            (path / "vendor/myclabs/deep-copy").rename(path / "detached-dependency")
        compare("dump-autoload-missing-dependency", "dump-autoload", compare_files=True)
        compare("show-missing-dependency", "show", ("--format=json",))
        for path in (official, native):
            manifest = path / "composer.json"
            original = json.loads(manifest.read_bytes())
            original["require"]["psr/log"] = "^3"
            manifest.write_text(json.dumps(original, indent=4) + "\n", encoding="utf-8")
        compare("validate-lock-mismatch", "validate", expected=2)
        compare("validate-lock-warning", "validate", ("--no-check-lock", "--strict"), expected=1)
        for path in (official, native):
            (path / "vendor").rename(path / "detached-vendor")
        compare("show-no-vendor", "show", ("--format=json",))
        compare("outdated-no-vendor", "outdated", ("--format=json", "--strict"))
        for path in (official, native):
            (path / "composer.json").rename(path / "detached-manifest.json")
        compare("validate-no-manifest", "validate", expected=3)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("probe", type=Path)
    parser.add_argument("project_comparison_directory", type=Path)
    arguments = parser.parse_args()
    probe = arguments.probe.resolve(strict=True)
    fixtures = arguments.project_comparison_directory.resolve(strict=True)
    work = Path(tempfile.mkdtemp(prefix="composerglass-inspection-"))
    composer = ["composer", "--no-plugins", "--no-scripts", "--no-ansi", "--no-interaction"]
    env = dict(os.environ, COMPOSER_HOME=str(fixtures / "composer-home"), COMPOSER_ROOT_VERSION="1.0.0",
               LC_ALL="C", TZ="UTC", COLUMNS="120")
    version = subprocess.check_output([*composer, "--version"], env=env, cwd=work, text=True)
    if not version.startswith("Composer version 2.11.3 "):
        parser.exit(69, "This comparison requires Composer 2.11.3.\n")
    platform = work / "platform.json"
    with platform.open("wb") as stream:
        subprocess.run([*composer, "show", "--platform", "--format=json"],
                       env=env, cwd=work, stdout=stream, check=True, timeout=30)
    print(f"Comparison files: {work}", flush=True)
    with ThreadPoolExecutor(len(PROJECTS)) as executor:
        jobs = {name: executor.submit(verify, name, fixtures, probe, composer, env, work, platform) for name in PROJECTS}
        failures = []
        for name, result in jobs.items():
            try:
                result.result()
            except Exception as error:
                failures.append(f"{name}: {error}")
        if failures:
            raise SystemExit("\n".join(failures))


if __name__ == "__main__":
    main()
