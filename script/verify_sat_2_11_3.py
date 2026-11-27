#!/usr/bin/env python3
"""Compare offline SAT graphs against Composer 2.11.3 using the native probe."""

import argparse
from concurrent.futures import ThreadPoolExecutor
import difflib
import json
import os
from pathlib import Path
import re
import random
import subprocess
import tempfile


def package(name, version, **links):
    return {"name": name, "version": version, "type": "metapackage", **links}


def manifest(require, packages, **fields):
    return {
        "name": "fixture/sat",
        "type": "project",
        "require": require,
        "repositories": [
            {"type": "package", "package": packages},
            {"packagist.org": False},
        ],
        "config": {"policy": False, "platform": {"php": "8.3.0"}},
        **fields,
    }


def coloring(names, adjacent):
    return [
        package(name, f"{color}.0.0", conflict={
            other: f"{color}.0.0" for other in adjacent(index)
        })
        for index, name in enumerate(names)
        for color in range(1, 4)
    ]


def cases():
    yield "backtrack", manifest(
        {"fixture/a": "*", "fixture/z": "*"},
        [
            package("fixture/a", "2.0.0", require={"fixture/left": "^2"}),
            package("fixture/a", "1.0.0", require={"fixture/left": "^1"}),
            package("fixture/left", "2.0.0", require={"fixture/shared": "^2"}),
            package("fixture/left", "1.0.0", require={"fixture/shared": "^1"}),
            package("fixture/z", "2.0.0", require={"fixture/right": "^2"}),
            package("fixture/z", "1.0.0", require={"fixture/right": "^1"}),
            package("fixture/right", "2.0.0", conflict={"fixture/shared": "^2"}),
            package("fixture/right", "1.0.0", require={"fixture/shared": "^1"}),
            package("fixture/shared", "2.0.0"),
            package("fixture/shared", "1.0.0"),
        ],
    ), 0

    yield "transitive-rule-order", manifest(
        {"fixture/a": "*", "fixture/b": "*"},
        [
            package("fixture/a", "1.0.0", require={"fixture/x": "*"}),
            package("fixture/b", "1.0.0", require={"fixture/y": "*"}),
            package("fixture/x", "1.0.0", require={"fixture/z": "*"}),
            package("fixture/y", "2.0.0", require={"fixture/z": "^1"}),
            package("fixture/y", "1.0.0", require={"fixture/z": "^2"}),
            package("fixture/z", "2.0.0"),
            package("fixture/z", "1.0.0"),
        ],
    ), 0

    yield "exact-development-branch", manifest(
        {"fixture/application": "*", "fixture/library": "1.x-dev"},
        [
            package("fixture/application", "1.0.0", require={"fixture/library": "^1"}),
            package("fixture/library", "1.0.0"),
            package("fixture/library", "1.x-dev"),
        ],
        **{"prefer-stable": True},
    ), 0

    cycle = [f"fixture/node-{i:02}" for i in range(51)]
    yield "odd-cycle", manifest(
        dict.fromkeys(cycle, "*"),
        coloring(cycle, lambda index: [cycle[(index + 1) % len(cycle)]]),
    ), 0

    clique = [f"fixture/node-{i}" for i in range(4)]
    yield "unsatisfiable", manifest(
        dict.fromkeys(clique, "*"),
        coloring(clique, lambda index: clique[index + 1:]),
    ), 2

    yield "providers-and-dev", manifest(
        {"fixture/production": "*", "fixture/provider-old": "*"},
        [
            package("fixture/production", "1.0.0", require={"fixture/spec": "^1.3"}),
            package("fixture/tools", "1.0.0", require={"fixture/spec": "^3.4"}),
            package("fixture/provider-old", "1.0.0", provide={"fixture/spec": ">=1.2 <2.0"}),
            package("fixture/provider-new", "1.0.0", provide={"fixture/spec": ">=3.0 <4.0"}),
        ],
        **{"require-dev": {"fixture/tools": "*", "fixture/provider-new": "*"}},
    ), 0

    yield "unselected-provider", manifest(
        {"fixture/spec": "^1"},
        [package("fixture/provider", "1.0.0", provide={"fixture/spec": "^1"})],
    ), 2

    yield "replaced-package", manifest(
        {"fixture/application": "*", "fixture/fork": "*"},
        [
            package("fixture/application", "1.0.0", require={"fixture/library": "^1"}),
            package("fixture/fork", "2.0.0", replace={"fixture/library": "^1"}),
            package("fixture/fork", "1.0.0", conflict={"fixture/library": "^1"}),
            package("fixture/library", "1.0.0"),
        ],
    ), 0

    yield "root-replacement-conflict", manifest(
        {"fixture/application": "*"},
        [
            package("fixture/application", "1.0.0", require={"fixture/library": "^2"}),
            package("fixture/library", "2.0.0"),
        ],
        replace={"fixture/library": "^1"},
    ), 2

    yield "platform-conflict", manifest(
        {"fixture/application": "*"},
        [
            package("fixture/application", "1.0.0", require={"fixture/bridge": "*"}),
            package("fixture/bridge", "2.0.0", require={"php": "^9"}),
            package("fixture/bridge", "1.0.0", conflict={"php": "^8"}),
        ],
    ), 2


def execute(command, directory, environment, logfile):
    with logfile.open("wb") as stream:
        return subprocess.run(
            command, cwd=directory, env=environment, stdout=stream, stderr=subprocess.STDOUT,
            timeout=90, check=False,
        ).returncode


def generated_case(seed):
    rng = random.Random(seed)
    names = [f"fixture/package-{index}" for index in range(rng.randint(4, 9))]
    rng.shuffle(names)
    packages = []
    for name in names:
        others = [other for other in names if other != name]
        for version in range(1, rng.randint(3, 5)):
            require, conflict = {}, {}
            for _ in range(rng.randrange(3)):
                if rng.random() < 0.6:
                    require[rng.choice(others)] = rng.choice(["^1", "^2", "^3", "^1 || ^3", "*"])
                else:
                    conflict[rng.choice(others)] = rng.choice(["^1", "^2", "^3"])
            links = {kind: values for kind, values in (("require", require), ("conflict", conflict)) if values}
            packages.append(package(name, f"{version}.0.0", **links))
    roots = {name: rng.choice(["*", "*", "*", "^1 || ^2"])
             for name in names[:rng.randrange(2, len(names) + 1)]}
    return f"generated-{seed:03}", manifest(roots, packages), None


def compare(name, fixture, expected, work, probe, composer, environment):
    root = work / name
    cli, native = root / "cli", root / "native"
    payload = (json.dumps(fixture, indent=4) + "\n").encode()
    for location in (cli, native):
        location.mkdir(parents=True)
        (location / "composer.json").write_bytes(payload)

    reference = execute(
        [composer, "--no-plugins", "--no-scripts", "--no-ansi", "--no-interaction",
         "update", "--no-install", "--no-audit"], cli, environment, root / "cli.log",
    )
    output = root / "native.lock"
    observed = execute(
        [str(probe), "update", str(native), str(work / "native-state"), "--inline-fixture",
         "--dry-run", f"--lock-output={output}", "--trace-resolution"],
        native, environment, root / "native.log",
    )
    if reference not in (0, 2) or observed != reference or (expected is not None and reference != expected):
        raise SystemExit(f"{name}: expected {expected}, Composer {reference}, Swift {observed}. See {root}")
    if reference == 0:
        original = (cli / "composer.lock").read_bytes()
        actual = output.read_bytes()
        if original != actual:
            diff = difflib.unified_diff(
                original.decode().splitlines(keepends=True),
                actual.decode().splitlines(keepends=True), "Composer", "Swift",
            )
            (root / "lock.diff").write_text("".join(diff))
            raise SystemExit(f"{name}: lockfile differs. See {root / 'lock.diff'}")
    elif output.exists() or (cli / "composer.lock").exists():
        raise SystemExit(f"{name}: a rejected update wrote a lockfile. See {root}")
    if (native / "composer.json").read_bytes() != payload or (native / "composer.lock").exists():
        raise SystemExit(f"{name}: Swift dry run changed the project. See {root}")
    if name == "backtrack" and "backtracking(package:" not in (root / "native.log").read_text():
        raise SystemExit(f"{name}: the native trace did not record backtracking. See {root}")
    return reference


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("probe", type=Path)
    parser.add_argument("--generated", type=int, default=0, help="number of seeded package graphs")
    args = parser.parse_args()
    if args.generated < 0:
        parser.error("--generated must be nonnegative")
    probe = args.probe.resolve(strict=True)
    composer = os.environ.get("COMPOSER_BINARY", "composer")
    environment = {key: value for key, value in os.environ.items() if not key.startswith("COMPOSER")}
    environment.update(COMPOSER_ROOT_VERSION="1.0.0", LC_ALL="C")
    work = Path(tempfile.mkdtemp(prefix="composerglass-sat-"))
    environment["COMPOSER_HOME"] = str(work / "composer-home")
    version = subprocess.check_output(
        [composer, "--version", "--no-ansi"], cwd=work, env=environment, text=True,
    )
    if not re.match(r"Composer version 2\.11\.3(?:\s|$)", version):
        raise SystemExit("Composer 2.11.3 is required")
    print(f"Comparison files: {work}", flush=True)
    for name, fixture, expected in cases():
        code = compare(name, fixture, expected, work, probe, composer, environment)
        print(f"{name} passed (exit {code})", flush=True)
    if args.generated:
        with ThreadPoolExecutor(max_workers=8) as executor:
            results = list(executor.map(
                lambda seed: compare(*generated_case(seed), work, probe, composer, environment),
                range(1, args.generated + 1),
            ))
        print(f"{len(results)} generated graphs passed, {results.count(2)} unsatisfiable.", flush=True)


if __name__ == "__main__":
    main()
