#!/usr/bin/env python3
"""The files of a release: which ones there must be, from which source, and with which sums.

release.yml builds them in separate jobs. Each job records what it built, one job joins them,
and the tests and the publication use that same set, checked again each time. Any missing,
extra, repeated, changed or foreign file is a failure. Needs only Python 3.11+ and Git.

  record KIND FOLDER     after a build: checks its files and leaves BUILD-KIND.json with them
  collect FOLDER OUTPUT  joins FOLDER/packages-KIND of all the builds and writes the sums
  verify FOLDER          checks a joined set; with --report, also that the tests approved it

The version and the commit are the ones of this checkout. Releases up to LAST_OF_FIVE are not of
this contract; packaging/release-test, which uses the rules in here, still accepts them.
"""

import argparse
import hashlib
import json
import os
import re
import shutil
import subprocess
import sys
import tomllib
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
MATRIX = ROOT / "packaging" / "release-test" / "matrix.toml"

# What each build must produce, by format: no more, no less.
CONTRACT = {
    "linux": {"deb": "traco_{version}_amd64.deb", "rpm": "traco-{version}-1.x86_64.rpm",
              "appimage": "traco-v{version}-x86_64.AppImage", "tarball": "traco-v{version}-x86_64-linux-gnu.tar.gz"},
    "flatpak": {"flatpak": "traco-v{version}-x86_64.flatpak"},
    "snap": {"snap": "traco-v{version}-x86_64.snap"},
}
# And the source code that the licenses of what is in some of them ask for, made by the same build. It is
# not a format: nothing installs it. See sources.py.
SOURCES = {"linux": "traco-v{version}-appimage-sources.tar", "flatpak": "traco-v{version}-flatpak-sources.tar",
           "snap": "traco-v{version}-snap-sources.tar"}
# What macos/release.sh makes. Apart from the formats: these are what the tests of Linux install, and
# macos/check_release.py checks and opens the disk image.
MACOS = "traco-v{version}-macos-arm64.dmg", "traco-v{version}-macos-sources.tar"
KINDS = (*CONTRACT, "macos")
# The last version only for Linux.
LAST_OF_LINUX = "1.0.0"
# The last version without a Snap and without these records, from before this repository.
LAST_OF_FIVE = "0.1.3"
# What the builds that bring a Java say about themselves, one "name value" per line; see docs/SNAP.md.
# Without it, nobody could tell which source to offer, nor two builds of the same version apart.
INFO_FILES = {"flatpak": "FLATPAK_BUILD_INFO", "snap": "SNAP_BUILD_INFO"}
COMMIT, BUILD_INFO = "SOURCE_COMMIT", "BUILD_INFO.json"
RECORDS = {COMMIT, BUILD_INFO, *INFO_FILES.values()}   # what a release has besides the packages, the sources and their sums
VERSION_LIKE = r"\d[\w.+~:-]*"
# "original" is the libjvm.so of the JDK; "embedded", the one in the package, without symbols.
JAVA = {"java-vendor": "Ubuntu", "java-version": r"21\.\d\S*", "java-origin": r"package openjdk-21-\S+ (\S+) amd64 source openjdk-21 \1",
        "java-libjvm-original": r"sha256:[0-9a-f]{64}", "java-libjvm-embedded": r"sha256:[0-9a-f]{64}"}
INFO_NEEDS = {
    "flatpak": {**JAVA, "rustc": VERSION_LIKE + r"( .*)?", "system": r"\S.*"},
    "snap": {**JAVA, "rustc": VERSION_LIKE + r"( .*)?", "system": r"\S.*", "snapcraft": VERSION_LIKE + " .*",
             "openjdk-21-jdk-headless": VERSION_LIKE, "architecture-variant": "amd64",   # never amd64v3: see snap_cpu.py
             "processors-tested": r"baseline( \w+)*"},
}
ENVIRONMENT = ("ImageOS", "ImageVersion", "GITHUB_RUN_ID", "GITHUB_RUN_ATTEMPT")
RECORD = {"kind": str, "version": str, "commit": str, "environment": dict, "files": dict}
APPROVED = ("pass", "warn")
STATUSES = ("pass", "warn", "fail", "error", "skip")


class Problem(Exception):
    """The files are not a valid release."""


def artifacts(version, kinds=tuple(CONTRACT)):
    """The name of the file of each format."""
    return {fmt: name.format(version=version) for kind in kinds for fmt, name in CONTRACT[kind].items()}


def sources(version):
    """The name of the file of sources of each build."""
    return {kind: name.format(version=version) for kind, name in SOURCES.items()}


def kinds_of(version):
    """What a release that is already published was built from. A new one always has all of KINDS."""
    return KINDS if numbers(version) > numbers(LAST_OF_LINUX) else tuple(CONTRACT)


def built_by(kind, version):
    if kind == "macos":
        return {name.format(version=version) for name in MACOS}
    return {*artifacts(version, [kind]).values(), sources(version)[kind], *([INFO_FILES[kind]] if kind in INFO_FILES else [])}


def has_all_formats(version):
    """Whether a release of this version is of this contract, whatever its files say."""
    return numbers(version) > numbers(LAST_OF_FIVE)


def numbers(version):
    if not (match := re.match(r"v?(\d+)\.(\d+)\.(\d+)(?![\d.])", version)):
        raise Problem(f"Not a version: {version!r}")
    return tuple(int(n) for n in match.groups())


def sums_name(version):
    return f"traco-v{version}-SHA256SUMS"


def sha256(path):
    with open(path, "rb") as file:
        return hashlib.file_digest(file, "sha256").hexdigest()


def require_folder(folder):
    if folder.is_symlink() or not folder.is_dir():
        raise Problem(f"Not a folder: {folder}")


def require_exactly(folder, names):
    """Only these files, each a regular one with something in it."""
    require_folder(folder)
    found = {path.name for path in folder.iterdir()}
    if found != set(names):
        raise Problem(f"{folder}: missing: {', '.join(sorted(set(names) - found)) or 'none'}; "
                      f"unexpected: {', '.join(sorted(found - set(names))) or 'none'}")
    for name in sorted(names):
        path = folder / name
        if path.is_symlink() or not path.is_file() or not path.stat().st_size:
            raise Problem(f"{path} is empty or not a regular file")


def read_json(path):
    def once(pairs):
        names = [name for name, _ in pairs]
        if repeated := {name for name in names if names.count(name) > 1}:
            raise ValueError(f"repeated: {', '.join(sorted(repeated))}")
        return dict(pairs)
    try:
        content = json.loads(path.read_text(), object_pairs_hook=once)
    except (OSError, ValueError) as exc:
        raise Problem(f"Cannot read {path}: {exc}") from None
    if not isinstance(content, dict):
        raise Problem(f"{path} is not a JSON object")
    return content


def check_types(what, content, fields):
    """Exactly these fields, each of its type."""
    if not isinstance(content, dict) or set(content) != set(fields):
        found = set(content) if isinstance(content, dict) else set()
        raise Problem(f"{what}: missing: {', '.join(sorted(set(fields) - found)) or 'none'}; "
                      f"unexpected: {', '.join(sorted(found - set(fields))) or 'none'}")
    for name, kind in fields.items():
        if type(content[name]) is not kind:
            raise Problem(f"{what}: {name} is not of type {kind.__name__}")


def check_source(what, record, version, commit):
    for key, wanted in (("version", version), ("commit", commit)):
        if record.get(key) != wanted:
            raise Problem(f"{what}: {key} {record.get(key)!r}, expected {wanted!r}")


def check_record(what, build, kind, version, commit):
    """The record of a build, by itself."""
    check_types(what, build, RECORD)
    check_source(what, build, version, commit)
    if build["kind"] != kind:
        raise Problem(f"{what}: is of {build['kind']!r}, expected {kind!r}")
    if unknown := set(build["environment"]) - set(ENVIRONMENT):
        raise Problem(f"{what}: unknown in environment: {', '.join(sorted(unknown))}")
    if not all(isinstance(value, str) and value for value in build["environment"].values()):
        raise Problem(f"{what}: environment has something that is not a text")
    if set(build["files"]) != built_by(kind, version):
        raise Problem(f"{what}: is not the record of these files")
    if not all(isinstance(value, str) and re.fullmatch("[0-9a-f]{64}", value) for value in build["files"].values()):
        raise Problem(f"{what}: invalid SHA-256")


def check_info(kind, path):
    """What a build says about what it used: everything needed, nothing twice, and without contradictions."""
    known = {}
    for line in path.read_text().splitlines():
        name, _, value = line.replace("\t", " ").partition(" ")
        name, value = name.split(":")[0], value.strip()   # dpkg writes PACKAGE:ARCHITECTURE
        if not name or not value or value.split()[0] in ("unknown", "(none)"):
            raise Problem(f"{path}: without a value: {line!r}")
        if name in known:
            raise Problem(f"{path}: {name} appears twice")
        known[name] = value
    if missing := [name for name in INFO_NEEDS[kind] if name not in known]:
        raise Problem(f"{path} does not have: {', '.join(missing)}")
    if wrong := [name for name, form in INFO_NEEDS[kind].items() if not re.fullmatch(form, known[name])]:
        raise Problem(f"{path}: invalid {wrong[0]}: {known[wrong[0]]!r}")
    # Ubuntu's version is the one of Java, with its own revision: 21.0.13.1+2-1~24.04.1.
    if (java := known["java-version"].split("-")[0]) != known["java-origin"].split()[2].split("-")[0]:
        raise Problem(f"{path}: Java {java} is not the one of its package: {known['java-origin']!r}")
    if kind == "snap" and known["java-origin"].split()[2] != known["openjdk-21-jdk-headless"]:
        raise Problem(f"{path}: the Java comes from {known['java-origin']!r}, but the version of its package is "
                      f"{known['openjdk-21-jdk-headless']}")


def record(kind, folder, version, commit):
    names = built_by(kind, version)
    require_exactly(folder, names)
    if kind in INFO_FILES:
        check_info(kind, folder / INFO_FILES[kind])
    content = {"kind": kind, "version": version, "commit": commit,
               "environment": {key: os.environ[key] for key in ENVIRONMENT if os.environ.get(key)},
               "files": {name: sha256(folder / name) for name in sorted(names)}}
    (folder / f"BUILD-{kind}.json").write_text(json.dumps(content, indent=2) + "\n")


def check_build(kind, folder, version, commit):
    """What `record` left, compared with the files that arrived."""
    record_name = f"BUILD-{kind}.json"
    names = built_by(kind, version)
    require_exactly(folder, {*names, record_name})
    build = read_json(folder / record_name)
    check_record(folder / record_name, build, kind, version, commit)
    for name in sorted(names):
        if sha256(folder / name) != build["files"][name]:
            raise Problem(f"{folder / name} changed after it was built")
    return build


def collect(folder, output, version, commit, kinds=KINDS):
    require_folder(folder)
    if links := [path for path in folder.rglob("*") if path.is_symlink()]:
        raise Problem(f"A link in place of a file or folder: {links[0]}")
    # First, because joining the folders would hide it. Without case: it matters in some systems.
    seen = {}
    for path in sorted(p for p in folder.rglob("*") if not p.is_dir()):
        other = seen.setdefault(path.name.casefold(), path)
        if other != path:
            raise Problem(f"The same name twice: {other} and {path}")
    wanted, found = {f"packages-{kind}" for kind in kinds}, {path.name for path in folder.iterdir()}
    if found != wanted:
        raise Problem(f"Builds: missing: {', '.join(sorted(wanted - found)) or 'none'}; "
                      f"unexpected: {', '.join(sorted(found - wanted)) or 'none'}")
    builds = {kind: check_build(kind, folder / f"packages-{kind}", version, commit) for kind in kinds}
    if output.exists() and any(output.iterdir()):
        raise Problem(f"{output} is not empty")
    output.mkdir(parents=True, exist_ok=True)
    for kind, build in builds.items():
        for name in build["files"]:
            shutil.copyfile(folder / f"packages-{kind}" / name, output / name)
    (output / COMMIT).write_text(commit + "\n")
    (output / BUILD_INFO).write_text(json.dumps({"version": version, "commit": commit, "builds": builds}, indent=2) + "\n")
    lines = [f"{sha256(path)}  {path.name}\n" for path in sorted(output.iterdir())]
    (output / sums_name(version)).write_text("".join(lines))
    verify(output, version, commit, kinds)


def published(version, kinds=None):
    """Everything in a release that its sums list."""
    return RECORDS.union(*(built_by(kind, version) for kind in kinds or kinds_of(version)))


def verify(folder, version, commit, kinds=KINDS):
    """Everything about the set that can be known without opening the packages."""
    require_exactly(folder, {*published(version, kinds), sums_name(version)})
    return check_metadata(folder, version, commit, kinds=kinds)


def check_metadata(folder, version, commit, packages=None, kinds=None):
    """The sums and the records of a set, and that the files are the ones they are of: all of them or,
    for who did not get the sources nor every package, the ones in `packages`. Returns the sum of each file."""
    kinds = kinds or kinds_of(version)
    listed = published(version, kinds)
    sums = {}
    for line in read_text(folder / sums_name(version)).splitlines():
        if not (match := re.fullmatch(r"([0-9a-f]{64})  (\S+)", line)) or match[2] in sums:
            raise Problem(f"{sums_name(version)}: invalid or repeated line: {line!r}")
        sums[match[2]] = match[1]
    if set(sums) != listed:
        raise Problem(f"{sums_name(version)} does not list exactly the files: {', '.join(sorted(set(sums) ^ listed))}")
    here = listed if packages is None else {*packages, *RECORDS}
    if absent := [name for name in sorted(here) if not (folder / name).is_file()]:
        raise Problem(f"Missing: {', '.join(absent)}")
    if wrong := [name for name in sorted(here) if sha256(folder / name) != sums[name]]:
        raise Problem(f"Wrong checksum: {', '.join(wrong)}")
    if (recorded := read_text(folder / COMMIT).strip()) != commit:
        raise Problem(f"{COMMIT} says {recorded}, expected {commit}")
    info = read_json(folder / BUILD_INFO)
    check_types(BUILD_INFO, info, {"version": str, "commit": str, "builds": dict})
    check_source(BUILD_INFO, info, version, commit)
    check_types(f"{BUILD_INFO}, builds", info["builds"], dict.fromkeys(kinds, dict))
    for kind, build in info["builds"].items():
        check_record(f"{BUILD_INFO}, {kind}", build, kind, version, commit)
        if build["files"] != {name: sums[name] for name in built_by(kind, version)}:
            raise Problem(f"{BUILD_INFO}, {kind}: not the files that were built")
    for kind, name in INFO_FILES.items():
        check_info(kind, folder / name)
    return sums


def read_text(path):
    try:
        return path.read_text()
    except (OSError, ValueError) as exc:
        raise Problem(f"Cannot read {path}: {exc}") from None


# --- Reports of the tests -----------------------------------------------------


def verdict(checks):
    """The result of an artifact or environment, from those of its checks."""
    statuses = {c["status"] for c in checks}
    return next((status for status in ("error", "fail", "warn", "pass") if status in statuses), "skip")


def load_matrix():
    with open(MATRIX, "rb") as file:
        return tomllib.load(file)


def unapproved(checks, required):
    """What is wrong with the checks that must all be there, once, and pass; "" if nothing."""
    names = [c["name"] for c in checks]
    problems = [f"{c['name']}: {c['status']}" for c in checks if c["name"] in required and c["status"] != "pass"]
    problems += [f"{name}: missing" for name in required if name not in names]
    problems += [f"{name}: {names.count(name)} times" for name in required if names.count(name) > 1]
    problems += [f"{name}: unexpected" for name in dict.fromkeys(names) if name not in required]
    return ", ".join(problems)


def check_report(what, report):
    """A finished report that does not contradict itself: nothing twice, and every result is the one
    that follows from its parts. Whether it is enough is for who uses it."""
    def fields(where, content, wanted):
        if not isinstance(content, dict):
            raise Problem(f"{what}: {where} is not an object")
        for name, kind in wanted.items():
            if type(content.get(name)) is not kind:
                raise Problem(f"{what}: {where}: {name} is missing or not of type {kind.__name__}")

    def results(where, unit):
        fields(where, unit, {"status": str, "checks": list})
        for check in unit["checks"]:
            fields(where, check, {"name": str, "status": str, "message": str})
            if check["status"] not in STATUSES:
                raise Problem(f"{what}: {where}: {check['name']} has an unknown result: {check['status']!r}")
        names = [check["name"] for check in unit["checks"]]
        if repeated := {name for name in names if names.count(name) > 1}:
            raise Problem(f"{what}: {where}: repeated checks: {', '.join(sorted(repeated))}")
        if unit["status"] != verdict(unit["checks"]):
            raise Problem(f"{what}: {where}: says {unit['status']!r}, but its checks say {verdict(unit['checks'])!r}")

    fields("the report", report, {"release": str, "commit": str, "status": str, "summary": dict,
                                  "formats": list, "distros": list, "artifacts": list, "cells": list})
    files, cells = {}, set()
    for artifact in report["artifacts"]:
        fields("an artifact", artifact, {"name": str, "format": str})
        name = artifact["name"]
        results(name, artifact)
        if name in files:
            raise Problem(f"{what}: {name} appears twice")
        if artifact.get("sha256") is not None and not re.fullmatch("[0-9a-f]{64}", str(artifact["sha256"])):
            raise Problem(f"{what}: {name}: invalid SHA-256")
        files[name] = artifact
    for cell in report["cells"]:
        fields("an environment", cell, {"distro": str, "format": str, "artifact": str, "sha256": str})
        where = f"{cell['format']} on {cell['distro']}"
        results(where, cell)
        tested = files.get(cell["artifact"], {})
        if (tested.get("format"), tested.get("sha256")) != (cell["format"], cell["sha256"]):
            raise Problem(f"{what}: {where}: {cell['artifact']} is not the file of that format in the report")
        key = cell["distro"], cell["artifact"]
        if key in cells:
            raise Problem(f"{what}: {where} appears twice")
        cells.add(key)
    units = report["artifacts"] + report["cells"]
    if report["summary"] != {s: sum(u["status"] == s for u in units) for s in STATUSES}:
        raise Problem(f"{what}: the summary is not of these results")
    failed = not report["cells"] or any(u["status"] in ("fail", "error") for u in units)
    if report["status"] != ("fail" if failed else "pass"):
        raise Problem(f"{what}: says {report['status']!r}, against its own results")


def verify_report(path, sums, version, commit):
    """The tests required before publishing ran on these very files and approved them."""
    report = read_json(path)
    check_report(path.name, report)
    if report["status"] != "pass":
        raise Problem(f"The tests did not pass: {report['status']!r}")
    if report["release"] not in (version, f"v{version}"):
        raise Problem(f"The tests are of version {report['release']!r}, expected {version!r}")
    if report["commit"] != commit:
        raise Problem(f"The tests are of commit {report['commit']!r}, expected {commit!r}")
    names = artifacts(version)
    if (tested := {a["format"]: a["name"] for a in report["artifacts"]}) != names or len(report["artifacts"]) != len(names):
        raise Problem(f"The tests are not of these files: {', '.join(sorted(set(tested.values()) ^ set(names.values())))}")
    for artifact in report["artifacts"]:
        if artifact["sha256"] != sums[artifact["name"]] or status_of(artifact, "checksum") != "pass":
            raise Problem(f"The tested {artifact['name']} is not this one, or its checksum was not checked")
    matrix = load_matrix()
    cells = {(c["distro"], c["format"]): c for c in report["cells"]}
    for distro in matrix["groups"]["pre-release"]:
        for fmt in matrix["distros"][distro]["formats"]:
            cell = cells.get((distro, fmt), {})
            if cell.get("status") not in APPROVED:
                raise Problem(f"Required test without approval: {fmt} on {distro}: {cell.get('status', 'did not run')}")
            if fmt == "snap" and (problem := unapproved(cell["checks"], matrix["snap"]["checks"])):
                raise Problem(f"The Snap was not fully proved on {distro}: {problem}")


def status_of(unit, check):
    return next((c["status"] for c in unit["checks"] if c["name"] == check), None)


def checkout():
    """Version and commit of the source this script is in. Not GITHUB_SHA: this is what was built."""
    with open(ROOT / "Cargo.toml", "rb") as file:
        version = tomllib.load(file)["package"]["version"]
    done = subprocess.run(["git", "-C", str(ROOT), "rev-parse", "HEAD"], capture_output=True, text=True)
    if done.returncode:
        raise Problem(f"Cannot tell the commit: {done.stderr.strip()}")
    return version, done.stdout.strip()


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    commands = parser.add_subparsers(dest="command", required=True)
    one = commands.add_parser("record")
    one.add_argument("kind", choices=KINDS)
    one.add_argument("folder", type=Path)
    join = commands.add_parser("collect")
    join.add_argument("folder", type=Path)
    join.add_argument("output", type=Path)
    check = commands.add_parser("verify")
    check.add_argument("folder", type=Path)
    check.add_argument("--report", type=Path, metavar="FILE", help="report.json of the tests required before publishing")
    args = parser.parse_args(argv)
    try:
        version, commit = checkout()
        if args.command == "record":
            record(args.kind, args.folder, version, commit)
        elif args.command == "collect":
            collect(args.folder, args.output, version, commit)
        else:
            sums = verify(args.folder, version, commit)
            if args.report:
                verify_report(args.report, sums, version, commit)
    except Problem as exc:
        print(f"Error: {exc}", file=sys.stderr)
        return 1
    print(f"{args.command}: ok, version {version}, commit {commit}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
