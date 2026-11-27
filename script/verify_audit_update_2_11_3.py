#!/usr/bin/env python3
"""Compare audit and full/partial updates against Composer on public projects."""

import argparse
from concurrent.futures import ThreadPoolExecutor
import json
import os
from pathlib import Path
import shutil
import subprocess
import tempfile


PROJECTS = (
    ("FreshRSS", "phpstan/phpstan", ()),
    ("BookStack", "aws/aws-sdk-php", ("aws/aws-sdk-php", "--with-dependencies")),
    ("SymfonyDemo", "symfony/console", ("symfony/console", "--no-dev")),
)
PROJECT_FILES = ("composer.json", "composer.lock", "vendor/composer/installed.json")


def snapshot(path):
    return {name: (path / name).read_bytes() for name in PROJECT_FILES if (path / name).is_file()}


def inventory(entries):
    data = json.loads(entries["vendor/composer/installed.json"])
    return sorted((entry["name"], entry["version"]) for entry in data["packages"])


def clone(source, destination):
    subprocess.run(["cp", "-cR", source, destination], check=True)


class Comparison:
    def __init__(self, probe, fixtures):
        self.probe = probe
        self.fixtures = fixtures
        self.work = Path(tempfile.mkdtemp(prefix="composerglass-audit-update-"))
        self.composer = ["composer", "--no-plugins", "--no-scripts", "--no-ansi", "--no-interaction"]
        self.env = dict(os.environ, COMPOSER_HOME=str(fixtures / "composer-home"), COMPOSER_ROOT_VERSION="1.0.0",
                        COMPOSER_NO_PROGRESS="1", LC_ALL="C", TZ="UTC")
        self.platform = self.work / "platform.json"
        self.cache = self.work / "native-cache"

    def initialize(self):
        version = subprocess.check_output([*self.composer, "--version"], env=self.env, cwd=self.work, text=True)
        if not version.startswith("Composer version 2.11.3 "):
            raise SystemExit("This comparison requires Composer 2.11.3.")
        if (self.fixtures / "native-cache" / "cache").is_dir():
            clone(self.fixtures / "native-cache" / "cache", self.work / "cached-archives")
            self.cache.mkdir()
            (self.work / "cached-archives").rename(self.cache / "cache")
        with self.platform.open("wb") as stream:
            subprocess.run([*self.composer, "show", "--platform", "--format=json"],
                           env=self.env, cwd=self.work, stdout=stream, check=True, timeout=30)
        print(f"Comparison files: {self.work}", flush=True)

    def run(self, args, project, out, err):
        with out.open("wb") as stdout, err.open("wb") as stderr:
            return subprocess.run(args, cwd=project, env=self.env, stdout=stdout, stderr=stderr,
                                  timeout=420, check=False).returncode

    def compare(self, label, directory, official, native, cli_args, swift_args, expected=None):
        evidence = directory / label
        evidence.mkdir()
        with ThreadPoolExecutor(2) as executor:
            a = executor.submit(self.run, [*self.composer, *cli_args], official,
                                evidence / "composer.stdout", evidence / "composer.stderr")
            native_args = [self.probe, swift_args[0], native, self.cache,
                           f"--platform-profile={self.platform}", *swift_args[1:]]
            b = executor.submit(self.run, native_args, native, evidence / "swift.stdout", evidence / "swift.stderr")
            statuses = a.result(), b.result()
        if statuses[0] != statuses[1] or (expected is not None and statuses[0] != expected):
            raise AssertionError(f"{evidence}: exits {statuses}, expected {expected}")
        return evidence, statuses[0]

    @staticmethod
    def compare_audit_output(evidence, compare_stderr=True):
        stdout, native_stdout = [
            (evidence / f"{side}.stdout").read_bytes() for side in ("composer", "swift")
        ]
        if stdout != native_stdout:
            raise AssertionError(f"{evidence}: audit JSON bytes differ")
        if compare_stderr and (evidence / "composer.stderr").read_bytes() != (evidence / "swift.stderr").read_bytes():
            raise AssertionError(f"{evidence}: audit stderr differs")
        return json.loads(stdout) if stdout else None

    def audit(self, root, source, label, flags, expected=None):
        before = snapshot(source)
        args = ["audit", "--format=json", *flags]
        evidence, status = self.compare(label, root, source, source, args, args, expected)
        output = self.compare_audit_output(evidence)
        if snapshot(source) != before:
            raise AssertionError(f"{evidence}: audit changed project files")
        print(f"{root.name} {label}: exit {status}, audit JSON and diagnostics agree", flush=True)
        return output

    def update(self, root, source, label, flags, *, executes, expected=0):
        case = root / (label + "-projects")
        case.mkdir()
        official, native = case / "composer", case / "swift"
        for project in (official, native):
            if executes:
                clone(source, project)
            else:
                project.mkdir()
                for name in PROJECT_FILES[:2]:
                    if (source / name).is_file():
                        shutil.copyfile(source / name, project / name)
        before = snapshot(native)
        selected = any(not flag.startswith("-") for flag in flags)
        mode = "update-selected" if selected else "update"
        cli_args = ["update", *flags, "--audit-format=json"] if executes else ["update", "--no-install", *flags]
        preview = case / "preview.lock"
        swift_args = [mode, *flags, "--audit-format=json"] if executes else [
            mode, *flags, "--dry-run", f"--lock-output={preview}"
        ]
        evidence, status = self.compare(label, root, official, native, cli_args, swift_args, expected)
        a, b = snapshot(official), snapshot(native)
        if a["composer.json"] != before["composer.json"] or b["composer.json"] != before["composer.json"]:
            raise AssertionError(f"{evidence}: update changed composer.json")
        if expected != 0:
            if a != before or b != before or preview.exists():
                raise AssertionError(f"{evidence}: failed update wrote project files")
            if expected == 2:
                official_error = (evidence / "composer.stderr").read_text()
                native_error = (evidence / "swift.stderr").read_text()
                if "affected by security advisories" not in official_error or 'blockedByPolicy("advisories")' not in native_error:
                    raise AssertionError(f"{evidence}: update was blocked for different reasons")
        elif executes:
            if a["composer.lock"] != b["composer.lock"] or inventory(a) != inventory(b):
                raise AssertionError(f"{evidence}: lockfile or installed versions differ")
            self.compare_audit_output(evidence, compare_stderr=False)
        else:
            if a["composer.lock"] != preview.read_bytes() or b != before:
                raise AssertionError(f"{evidence}: lockfile differs or native dry run wrote project files")
            if label == "update-unknown":
                message = 'Package "composerglass-fixture/nonexistent-package" listed for update is not locked.'
                if any(message not in (evidence / f"{side}.stderr").read_text() for side in ("composer", "swift")):
                    raise AssertionError(f"{evidence}: missing selection warning")
        print(f"{root.name} {label}: exit {status}, lockfile and execution effects agree", flush=True)

    def public_project(self, entry):
        name, selected, executed = entry
        root = self.work / name
        root.mkdir()
        seed = self.fixtures / name / "release"
        project = self.fixtures / name / "official"
        original_audit = self.audit(root, project, "audit-installed", [])
        self.audit(root, project, "audit-locked", ["--locked"])
        for flags, label in [(["--no-dev"], "production"), (["--direct"], "direct")]:
            self.audit(root, project, "audit-installed-" + label, flags)
            self.audit(root, project, "audit-locked-" + label, ["--locked", *flags])
        self.update(root, seed, "update-full", [], executes=False)
        self.update(root, seed, "update-selected", [selected], executes=False)
        self.update(root, seed, "update-selected-dependencies", [selected, "--with-dependencies"], executes=False)
        self.update(root, project, "update-executed", list(executed), executes=True)
        if name == "SymfonyDemo":
            before = snapshot(project)
            self.compare(
                "update-dry-run", root, project, project,
                ["update", selected, "--dry-run"], ["update-selected", selected, "--dry-run"], expected=0
            )
            if snapshot(project) != before:
                raise AssertionError(f"{root}: dry run changed project files")
            print(f"{name} update-dry-run: exit 0, project files unchanged", flush=True)
        if name == "FreshRSS":
            self.update(root, seed, "update-unknown", ["composerglass-fixture/nonexistent-package"], executes=False)
            self.update(root, seed, "update-wildcard", ["phpstan/*"], executes=False)
            unlocked = root / "without-lock"
            unlocked.mkdir()
            shutil.copyfile(seed / "composer.json", unlocked / "composer.json")
            self.update(root, unlocked, "update-selected-without-lock", [selected], executes=False, expected=3)
            self.audit(root, seed, "audit-without-vendor", [], expected=1)
            self.audit(root, seed, "audit-locked-without-vendor", ["--locked"], expected=1)
        if name == "BookStack":
            self.update(root, project, "update-full-executed", [], executes=True)
            override = root / "audit-policy"
            clone(project, override)
            manifest = override / "composer.json"
            config = json.loads(manifest.read_bytes())
            config.setdefault("config", {})["policy"] = False
            manifest.write_text(json.dumps(config), encoding="utf-8")
            self.audit(root, override, "audit-policies-disabled", [], expected=0)
            advisory = next(iter(original_audit["advisories"].values()))[0]["advisoryId"]
            config["config"]["policy"] = {
                "advisories": {"audit": "report", "ignore-id": {advisory: "Parity test exception"}}
            }
            manifest.write_text(json.dumps(config), encoding="utf-8")
            self.audit(root, override, "audit-ignored-reason", [], expected=0)

    def wallabag(self):
        root = self.work / "Wallabag"
        seed = root / "release"
        seed.mkdir(parents=True)
        for name in PROJECT_FILES[:2]:
            subprocess.run(["curl", "--fail", "--silent", "--show-error", "--location", "--retry", "2",
                            f"https://raw.githubusercontent.com/wallabag/wallabag/2.6.13/{name}",
                            "-o", seed / name], check=True, timeout=120)
        self.audit(root, seed, "audit-locked", ["--locked"], expected=1)
        self.update(root, seed, "update-blocked", [], executes=True, expected=2)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("probe", type=Path)
    parser.add_argument("project_comparison_directory", type=Path)
    args = parser.parse_args()
    comparison = Comparison(args.probe.resolve(strict=True), args.project_comparison_directory.resolve(strict=True))
    comparison.initialize()
    with ThreadPoolExecutor(4) as executor:
        jobs = {entry[0]: executor.submit(comparison.public_project, entry) for entry in PROJECTS}
        jobs["Wallabag"] = executor.submit(comparison.wallabag)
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
