#!/usr/bin/env python3
"""Compare native install, require and remove with Composer on public releases."""

import argparse
from concurrent.futures import ThreadPoolExecutor
import json
import os
from pathlib import Path
import shutil
import subprocess
import tempfile


PROJECTS = (
    ("FreshRSS", "FreshRSS/FreshRSS", "1.28.0",
     "psr/log", ("phpstan/phpstan-strict-rules", "--dev"), 0),
    ("BookStack", "BookStackApp/BookStack", "v25.11",
     "symfony/uid:^7.3", ("predis/predis",), 2),
    ("SymfonyDemo", "symfony/demo", "v2.9.0",
     "psr/cache", ("symfony/apache-pack",), 2),
)
ABSENT_PACKAGE = "composerglass-fixture/nonexistent-package"
PROJECT_FILES = ("composer.json", "composer.lock")


def snapshot(project):
    return {name: (project / name).read_bytes() for name in PROJECT_FILES if (project / name).is_file()}


def packages(project):
    path = project / "vendor/composer/installed.json"
    if not path.is_file():
        return []
    return sorted((entry["name"], entry["version"]) for entry in json.loads(path.read_bytes())["packages"])


def run(command, project, env, log):
    with log.open("wb") as stream:
        return subprocess.run(
            command, cwd=project, env=env, stdout=stream, stderr=subprocess.STDOUT,
            timeout=420, check=False,
        ).returncode


def verify_project(entry, probe, composer, work, env):
    name, repository, tag, add, remove, retained_status = entry
    root = work / name
    release = root / "release"
    release.mkdir(parents=True)
    archive = root / "source.tar.gz"
    subprocess.run([
        "curl", "--fail", "--silent", "--show-error", "--location", "--retry", "2",
        f"https://codeload.github.com/{repository}/tar.gz/refs/tags/{tag}", "-o", archive,
    ], check=True, timeout=180)
    subprocess.run(["tar", "-xzf", archive, "--strip-components=1", "-C", release], check=True, timeout=180)
    official = root / "official"
    native = root / "native"
    for path in (official, native):
        shutil.copytree(release, path, symlinks=True)

    def compare(label, action, arguments, expected, verify_unchanged=False):
        evidence = root / label
        evidence.mkdir()
        before = [snapshot(project) for project in (official, native)]
        native_command = [
            probe, action, native, work / "native-cache",
            f"--platform-profile={work / 'platform.json'}", *arguments,
        ]
        with ThreadPoolExecutor(2) as executor:
            official_result = executor.submit(
                run, [*composer, action, *arguments], official, env, evidence / "composer.log"
            )
            native_result = executor.submit(run, native_command, native, env, evidence / "native.log")
            statuses = (official_result.result(), native_result.result())
        after = [snapshot(project) for project in (official, native)]
        for origin, previous, current in zip(("composer", "native"), before, after):
            for name, data in previous.items():
                (evidence / f"{origin}.before.{name}").write_bytes(data)
            for name, data in current.items():
                (evidence / f"{origin}.{name}").write_bytes(data)
        if statuses != (expected, expected):
            raise AssertionError(f"{evidence}: exits {statuses}, expected {(expected, expected)}")
        if after[0].get("composer.lock") != after[1].get("composer.lock"):
            raise AssertionError(f"{evidence}: composer.lock bytes differ")
        if json.loads(after[0]["composer.json"]) != json.loads(after[1]["composer.json"]):
            raise AssertionError(f"{evidence}: composer.json fields differ")
        if verify_unchanged and before != after:
            raise AssertionError(f"{evidence}: the command changed the project files")
        if packages(official) != packages(native):
            raise AssertionError(f"{evidence}: installed package names or versions differ")
        print(f"{root.name} {label}: exit {expected}, lockfile and installed versions agree", flush=True)

    compare("install-locked", "install", [], 0, verify_unchanged=True)
    compare("require", "require", [add], 0)
    compare("remove-direct", "remove", list(remove), 0)
    compare("remove-absent", "remove", [ABSENT_PACKAGE], 0, verify_unchanged=True)
    compare("require-incompatible", "require", ["psr/log:^999"], 2, verify_unchanged=True)
    compare("remove-added", "remove", [add.split(":")[0]], retained_status)

    if name == "SymfonyDemo":
        compare("install-no-dev", "install", ["--no-dev"], 0, verify_unchanged=True)
    if name != "FreshRSS":
        return

    def edit_manifest(edit):
        for project in (official, native):
            path = project / "composer.json"
            contents = json.loads(path.read_bytes())
            edit(contents)
            path.write_text(json.dumps(contents, indent=4) + "\n", encoding="utf-8")

    compare("require-unknown", "require", [ABSENT_PACKAGE], 1, verify_unchanged=True)
    compare("require-unknown-explicit", "require", [ABSENT_PACKAGE + ":^1"], 2, verify_unchanged=True)
    edit_manifest(lambda manifest: manifest.update({"extra": {"parity-test": True}}))
    compare("install-stale-compatible", "install", [], 0, verify_unchanged=True)
    edit_manifest(lambda manifest: manifest["require"].update({"psr/log": "^3"}))
    compare("install-missing-root", "install", [], 4, verify_unchanged=True)
    edit_manifest(lambda manifest: manifest["require"].pop("psr/log"))
    edit_manifest(lambda manifest: manifest["require"].update({"ext-composerglass-fixture": "*"}))
    compare("install-missing-platform", "install", [], 2, verify_unchanged=True)
    edit_manifest(lambda manifest: manifest["require"].pop("ext-composerglass-fixture"))
    for project in (official, native):
        lock = project / "composer.lock"
        data = json.loads(lock.read_bytes())
        data["content-hash"] = "VCS merge conflict detected. Please run `composer update --lock`."
        lock.write_text(json.dumps(data, indent=4) + "\n", encoding="utf-8")
    compare("install-merge-conflict", "install", [], 4, verify_unchanged=True)
    for project in (official, native):
        (project / "composer.lock").unlink()
    compare("install-unlocked", "install", [], 0)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("probe", type=Path)
    args = parser.parse_args()
    probe = args.probe.resolve(strict=True)
    composer = ["composer", "--no-plugins", "--no-scripts", "--no-ansi", "--no-interaction"]
    work = Path(tempfile.mkdtemp(prefix="composerglass-project-commands-"))
    env = dict(os.environ, COMPOSER_HOME=str(work / "composer-home"), COMPOSER_ROOT_VERSION="1.0.0",
               COMPOSER_NO_PROGRESS="1", LC_ALL="C")
    version = subprocess.check_output([*composer, "--version"], env=env, cwd=work, text=True)
    if not version.startswith("Composer version 2.11.3 "):
        parser.exit(69, "This comparison requires Composer 2.11.3.\n")
    print(f"Comparison files: {work}", flush=True)
    with (work / "platform.json").open("wb") as stream:
        subprocess.run(
            [*composer, "show", "--platform", "--format=json"],
            env=env, cwd=work, stdout=stream, check=True, timeout=30,
        )
    with ThreadPoolExecutor(len(PROJECTS)) as executor:
        list(executor.map(lambda entry: verify_project(entry, probe, composer, work, env), PROJECTS))


if __name__ == "__main__":
    main()
