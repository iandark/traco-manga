"""Tests of release_files.py, with small stand-ins for the packages.

    python3 packaging/test_release_files.py
"""

import contextlib
import copy
import io
import json
import shutil
import tempfile
import tomllib
import unittest
from pathlib import Path
from unittest import mock

import release_files as rf

VERSION, COMMIT = "1.2.3", "a" * 40
JAVA = f"""java-vendor Ubuntu
java-version 21.0.1+2-1-26.04.1-Ubuntu
java-origin package openjdk-21-jre-headless 21.0.1+2-1~26.04.1 amd64 source openjdk-21 21.0.1+2-1~26.04.1
java-libjvm-original sha256:{"b" * 64}
java-libjvm-embedded sha256:{"d" * 64}
rustc 1.0.0 (abc 2026-01-01)
gtk4 4.24.0
system ubuntu-26.04-server-cloudimg-amd64.img sha256:{"c" * 64}
"""
INFO = {
    "FLATPAK_BUILD_INFO": JAVA.replace("26.04.1", "24.04.1"),
    # As `snap list` and dpkg write them.
    "SNAP_BUILD_INFO": """snapcraft          9.3.0                           19676  9.x/stable     canonical**  classic
libarchive13t64:amd64\t3.8.5-1ubuntu2.4
openjdk-21-jdk-headless:amd64\t21.0.1+2-1~26.04.1
architecture-variant amd64
processors-tested baseline Nehalem SandyBridge Haswell
""" + JAVA}


class Files(unittest.TestCase):
    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.root = Path(folder.name)
        self.built, self.dist = self.root / "built", self.root / "dist"
        for kind in rf.KINDS:
            folder = self.built / f"packages-{kind}"
            folder.mkdir(parents=True)
            for name in rf.built_by(kind, VERSION):
                (folder / name).write_text(INFO.get(name, f"content of {name}"))
            rf.record(kind, folder, VERSION, COMMIT)
        self.snap = self.built / "packages-snap"
        self.snap_file = f"traco-v{VERSION}-x86_64.snap"

    def collect(self):
        rf.collect(self.built, self.dist, VERSION, COMMIT)

    def verify(self):
        return rf.verify(self.dist, VERSION, COMMIT)

    def refused(self, action, text):
        with self.assertRaisesRegex(rf.Problem, text):
            action()

    def write_sums(self):
        """The sums of what is there now, as somebody who changed a file could also do."""
        path = self.dist / rf.sums_name(VERSION)
        path.write_text("".join(f"{rf.sha256(f)}  {f.name}\n" for f in sorted(self.dist.iterdir()) if f != path))


class Collect(Files):
    def test_the_six_formats_their_sources_and_their_origin(self):
        self.collect()
        self.assertEqual({p.name for p in self.dist.iterdir()},
                         {*rf.artifacts(VERSION).values(), "SNAP_BUILD_INFO", "FLATPAK_BUILD_INFO", "SOURCE_COMMIT", "BUILD_INFO.json",
                          "traco-v1.2.3-SHA256SUMS", "traco-v1.2.3-appimage-sources.tar", "traco-v1.2.3-flatpak-sources.tar",
                          "traco-v1.2.3-snap-sources.tar", "traco-v1.2.3-macos-arm64.dmg", "traco-v1.2.3-macos-sources.tar"})
        self.assertEqual(len(rf.artifacts(VERSION)), 6)
        self.assertEqual((self.dist / "SOURCE_COMMIT").read_text(), COMMIT + "\n")
        self.assertEqual(set(self.verify()), {p.name for p in self.dist.iterdir()} - {rf.sums_name(VERSION)})

    def test_any_missing_file(self):
        for kind in rf.KINDS:
            for name in rf.built_by(kind, VERSION):
                path = self.built / f"packages-{kind}" / name
                content = path.read_bytes()
                path.unlink()
                self.refused(self.collect, f"missing: {name}")
                self.assertFalse(self.dist.exists())
                path.write_bytes(content)
        self.collect()

    def test_missing_build(self):
        shutil.rmtree(self.snap)
        self.refused(self.collect, "missing: packages-snap")

    def test_empty_file(self):
        (self.snap / self.snap_file).write_bytes(b"")
        self.refused(self.collect, "empty")

    def test_repeated_name(self):
        shutil.copy(self.snap / self.snap_file, self.built / "packages-linux")
        self.refused(self.collect, "same name twice")

    def test_repeated_name_with_another_case(self):
        (self.built / "packages-linux" / self.snap_file.upper()).write_text("x")
        self.refused(self.collect, "same name twice")

    def test_second_file_of_a_format(self):
        (self.snap / "traco-v1.2.2-x86_64.snap").write_text("old")
        self.refused(self.collect, "unexpected: traco-v1.2.2")

    def test_unknown_build(self):
        (self.built / "packages-other").mkdir()
        self.refused(self.collect, "unexpected: packages-other")

    def test_file_changed_after_the_build(self):
        (self.snap / self.snap_file).write_text("another")
        self.refused(self.collect, "changed after it was built")

    def test_build_of_another_commit_or_version(self):
        for key in ("commit", "version"):
            path = self.snap / "BUILD-snap.json"
            kept = path.read_text()
            path.write_text(json.dumps({**json.loads(kept), key: "other"}))
            self.refused(self.collect, f"{key} 'other', expected")
            path.write_text(kept)

    def test_file_of_another_version(self):
        (self.snap / self.snap_file).rename(self.snap / "traco-v1.2.4-x86_64.snap")
        self.refused(self.collect, "missing: traco-v1.2.3-x86_64.snap; unexpected: traco-v1.2.4-x86_64.snap")

    def test_unreadable_record(self):
        path = self.snap / "BUILD-snap.json"
        good = path.read_text()
        for content in ("{", "[]", good.replace('"kind": "snap",', '"kind": "linux", "kind": "snap",'),
                        good.replace('"environment": {', '"environment": {"ImageOS": "a", "ImageOS": "b"')):
            path.write_text(content)
            self.refused(self.collect, "Cannot read|not a JSON object")

    def test_record_with_other_fields_or_types(self):
        path = self.snap / "BUILD-snap.json"
        good = json.loads(path.read_text())
        for change, text in (({"kind": "linux"}, "is of 'linux', expected 'snap'"), ({"kind": None}, "kind is not of type str"),
                             ({"environment": True}, "environment is not of type dict"), ({"environment": []}, "not of type dict"),
                             ({"environment": {"PATH": "/"}}, "unknown in environment: PATH"),
                             ({"environment": {"ImageOS": 1}}, "not a text"), ({"files": []}, "files is not of type dict"),
                             ({"files": {**good["files"], "x": "0" * 64}}, "not the record of these files"),
                             ({"files": dict.fromkeys(good["files"], "0")}, "invalid SHA-256"),
                             ({"version": 1}, "version is not of type str"), ({"approved": True}, "unexpected: approved")):
            path.write_text(json.dumps({**good, **change}))
            self.refused(self.collect, text)
        for key in good:
            path.write_text(json.dumps({k: v for k, v in good.items() if k != key}))
            self.refused(self.collect, f"missing: {key}")

    def test_links_are_not_followed(self):
        elsewhere = self.root / "elsewhere"
        self.snap.rename(elsewhere)
        self.snap.symlink_to(elsewhere)
        self.refused(self.collect, "A link in place of")
        self.snap.unlink()
        elsewhere.rename(self.snap)
        (self.snap / self.snap_file).rename(self.root / "file")
        (self.snap / self.snap_file).symlink_to(self.root / "file")
        self.refused(self.collect, "A link in place of")
        self.assertFalse(self.dist.exists())

    def test_output_with_something_in_it(self):
        self.dist.mkdir()
        (self.dist / "old").write_text("x")
        self.refused(self.collect, "not empty")

    def record_with(self, kind, change):
        folder = self.built / f"packages-{kind}"
        (folder / f"BUILD-{kind}.json").unlink(missing_ok=True)
        path = folder / rf.INFO_FILES[kind]
        path.write_text(change(INFO[path.name]))
        rf.record(kind, folder, VERSION, COMMIT)

    def test_what_a_build_says_about_what_it_used(self):
        for kind, name in rf.INFO_FILES.items():
            self.record_with(kind, lambda info: info)
            for line in INFO[name].splitlines():
                key = line.replace("\t", " ").split()[0].split(":")[0]
                if key in rf.INFO_NEEDS[kind]:
                    self.refused(lambda: self.record_with(kind, lambda info: info.replace(line + "\n", "")), f"does not have: {key}")
                self.refused(lambda: self.record_with(kind, lambda info: info + line + "\n"), f"{key} appears twice")
                self.refused(lambda: self.record_with(kind, lambda info: info.replace(line, f"{key} unknown")), "without a value")
        self.refused(lambda: self.record_with("snap", lambda info: info + "java-vendor Other\n"), "java-vendor appears twice")

    def test_what_contradicts_itself_or_is_not_a_version(self):
        for old, new, text in (("architecture-variant amd64", "architecture-variant amd64v3", "invalid architecture-variant"),
                               ("tested baseline Nehalem", "tested Haswell", "invalid processors-tested"),
                               ("java-version 21", "java-version ?21", "invalid java-version"),
                               ("original sha256:b", "original sha256:z", "invalid java-libjvm-original"),
                               ("java-libjvm-original", "java-libjvm", "does not have: java-libjvm-original"),
                               ("embedded sha256:d", "embedded d", "invalid java-libjvm-embedded"),
                               ("vendor Ubuntu", "vendor Eclipse Adoptium", "invalid java-vendor"),
                               ("java-version 21.0.1+2", "java-version 21.0.1+3", "Java 21.0.1\\+3 is not the one of its package"),
                               ("source openjdk-21 21.0.1+2", "source openjdk-21 21.0.1+1", "invalid java-origin"),
                               ("package openjdk-21-jre-headless", "package temurin-21-jdk", "invalid java-origin"),
                               (" amd64 source", " amd64v3 source", "invalid java-origin"),
                               ("headless:amd64\t21.0.1", "headless:amd64\t21.0.2", "but the version of its package is 21.0.2"),
                               ("java-origin package", "java-origin somewhere", "invalid java-origin")):
            self.assertIn(old, INFO["SNAP_BUILD_INFO"])
            self.refused(lambda: self.record_with("snap", lambda info: info.replace(old, new)), text)

    def test_the_versions_that_ubuntu_uses_are_accepted(self):
        for java, package in (("21.0.13.1+2-1-26.04.1-Ubuntu", "21.0.13.1+2-1~26.04.1"), ("21.0.14+7-Ubuntu-1", "21.0.14+7-1")):
            self.record_with("snap", lambda info: info.replace("21.0.1+2-1-26.04.1-Ubuntu", java).replace("21.0.1+2-1~26.04.1", package))


class Verify(Files):
    def setUp(self):
        super().setUp()
        self.collect()

    def test_wrong_checksum(self):
        (self.dist / self.snap_file).write_text("another")
        self.refused(self.verify, f"Wrong checksum: {self.snap_file}")

    def test_changed_together_with_its_checksum(self):
        (self.dist / self.snap_file).write_text("another")
        self.write_sums()
        self.refused(self.verify, "not the files that were built")

    def test_missing_even_from_the_sums(self):
        (self.dist / self.snap_file).unlink()
        self.write_sums()
        self.refused(self.verify, f"missing: {self.snap_file}")

    def test_extra_file(self):
        (self.dist / "extra").write_text("x")
        self.refused(self.verify, "unexpected: extra")

    def test_the_joined_record(self):
        path = self.dist / "BUILD_INFO.json"
        good = json.loads(path.read_text())
        snap = good["builds"]["snap"]
        for change, text in (({"builds": {**good["builds"], "snap": {**snap, "kind": "linux"}}}, "is of 'linux', expected 'snap'"),
                             ({"builds": {**good["builds"], "snap": {**snap, "environment": True}}}, "environment is not of type dict"),
                             ({"builds": {k: v for k, v in good["builds"].items() if k != "snap"}}, "missing: snap"),
                             ({"builds": {**good["builds"], "other": snap}}, "unexpected: other"),
                             ({"builds": []}, "builds is not of type dict"), ({"version": "9.9.9"}, "version '9.9.9'"),
                             ({"note": "x"}, "unexpected: note")):
            path.write_text(json.dumps({**good, **change}))
            self.write_sums()
            self.refused(self.verify, text)

    def test_what_the_builds_say_is_checked_again(self):
        path = self.dist / "SNAP_BUILD_INFO"
        path.write_text(path.read_text() + "java-vendor Other\n")
        self.write_sums()
        self.refused(self.verify, "not the files that were built")
        self.refused(lambda: rf.check_info("snap", path), "java-vendor appears twice")

    def test_which_releases_are_of_this_contract(self):
        for version, wanted in (("0.1.0", False), ("v0.1.3", False), ("0.1.4", True), ("v0.1.10", True), ("1.0.0", True), ("0.2.0-rc1", True)):
            self.assertEqual(rf.has_all_formats(version), wanted, version)
        for version in ("", "latest", "1.2", "1.2.3.4"):
            self.refused(lambda: rf.has_all_formats(version), "Not a version")

    def test_the_ones_up_to_1_0_0_are_only_for_linux(self):
        for version, has in (("1.0.0", False), ("v1.0.1", True), ("1.1.0", True)):
            self.assertEqual(any("macos" in name for name in rf.published(version)), has, version)
            self.assertNotIn("dmg", " ".join(rf.artifacts(version).values()), "the tests of Linux do not install it")
        # Never a new one without it.
        (self.dist / "traco-v1.2.3-macos-arm64.dmg").unlink()
        self.refused(self.verify, "missing: traco-v1.2.3-macos-arm64.dmg")

    def test_repeated_line(self):
        path = self.dist / rf.sums_name(VERSION)
        path.write_text(path.read_text() + path.read_text().splitlines()[0] + "\n")
        self.refused(self.verify, "repeated line")

    def test_another_commit_or_version(self):
        self.refused(lambda: rf.verify(self.dist, VERSION, "b" * 40), "SOURCE_COMMIT says")
        self.refused(lambda: rf.verify(self.dist, "1.2.4", COMMIT), "missing: .*1.2.4")


class Approval(Files):
    """`verify --report`, the last step before publishing."""

    def setUp(self):
        super().setUp()
        self.collect()
        self.sums = self.verify()
        names = rf.artifacts(VERSION)
        matrix = tomllib.loads(rf.MATRIX.read_text())
        self.required = [(d, f) for d in matrix["groups"]["pre-release"] for f in matrix["distros"][d]["formats"]]
        self.snap_checks = matrix["snap"]["checks"]

        def checks(*names):
            return [{"name": n, "status": "pass", "message": "", "seconds": 0} for n in names]
        self.report = self.finish({
            "release": VERSION, "commit": COMMIT, "formats": list(names), "distros": matrix["groups"]["pre-release"],
            "artifacts": [{"name": n, "format": f, "sha256": self.sums[n], "status": "pass", "checks": checks("checksum")}
                          for f, n in names.items()],
            "cells": [{"distro": d, "format": f, "artifact": names[f], "sha256": self.sums[names[f]], "status": "pass",
                       "checks": checks(*(self.snap_checks if f == "snap" else ["install", "launch"]))} for d, f in self.required]})

    @staticmethod
    def finish(report):
        """What follows from the results: whoever changed one could change these too."""
        for unit in (units := report["artifacts"] + report["cells"]):
            unit["status"] = rf.verdict(unit["checks"])
        report["summary"] = {s: sum(u["status"] == s for u in units) for s in rf.STATUSES}
        report["status"] = "fail" if any(u["status"] in ("fail", "error") for u in units) else "pass"
        return report

    def approve(self, report):
        path = self.root / "report.json"
        path.write_text(json.dumps(report))
        rf.verify_report(path, self.sums, VERSION, COMMIT)

    def changed(self, change, finish=True):
        report = copy.deepcopy(self.report)
        change(report)
        return self.finish(report) if finish else report

    def snaps(self, report):
        return [c for c in report["cells"] if c["format"] == "snap"]

    def test_approved(self):
        self.approve(self.report)
        self.approve({**self.report, "release": f"v{VERSION}"})

    def test_what_other_formats_may_not_do_is_accepted(self):
        """FUSE and the sandbox of Flatpak in a container, and old packages that do not install."""
        def change(report):
            for cell in report["cells"]:
                if cell["format"] != "snap":
                    cell["checks"] += [{"name": n, "status": "skip", "message": "x"} for n in ("fuse", "sandbox", "upgrade")]
        self.approve(self.changed(change))

    def test_the_snap_needs_each_of_its_checks(self):
        self.assertEqual(len(self.snap_checks), 18)
        for index in range(2):
            for name in self.snap_checks:
                for status in ("skip", "warn", None):
                    def change(report):
                        cell = self.snaps(report)[index]
                        cell["checks"] = [c for c in cell["checks"] if c["name"] != name or status]
                        for check in cell["checks"]:
                            check["status"] = status if check["name"] == name else "pass"
                    self.refused(lambda: self.approve(self.changed(change)), f"not fully proved on ubuntu.*{name}: ")

    def test_only_confinement_is_not_enough(self):
        def change(report):
            for cell in self.snaps(report):
                cell["checks"] = [c for c in cell["checks"] if c["name"] == "confinement"]
        self.refused(lambda: self.approve(self.changed(change)), "environment: missing")

    def test_a_check_that_nobody_knows(self):
        self.refused(lambda: self.approve(self.changed(lambda r: self.snaps(r)[0]["checks"].append(
            {"name": "other", "status": "pass", "message": ""}))), "other: unexpected")

    def test_nothing_appears_twice(self):
        failed = {"name": "install", "status": "fail", "message": ""}
        for change, text in ((lambda r: r["cells"].insert(0, {**r["cells"][0], "checks": [failed]}), "appears twice"),
                             (lambda r: r["cells"].append(r["cells"][0]), "appears twice"),
                             (lambda r: r["artifacts"].append(r["artifacts"][0]), "appears twice"),
                             (lambda r: r["cells"][0]["checks"].insert(0, failed), "repeated checks: install"),
                             (lambda r: self.snaps(r)[0]["checks"].append(self.snaps(r)[0]["checks"][0]), "repeated checks")):
            self.refused(lambda: self.approve(self.changed(change)), text)

    def test_the_totals_follow_from_the_results(self):
        def failed_inside(report):
            report["cells"][0]["checks"][0]["status"] = "fail"
        self.refused(lambda: self.approve(self.changed(failed_inside)), "did not pass")
        self.refused(lambda: self.approve(self.changed(failed_inside, finish=False)), "its checks say 'fail'")

        def failed_cell(report):
            failed_inside(report)
            report["cells"][0]["status"] = "fail"
        self.refused(lambda: self.approve(self.changed(failed_cell, finish=False)), "summary is not of these results")
        self.refused(lambda: self.approve(self.changed(lambda r: r["summary"].update({"pass": 0}), finish=False)), "summary")

    def test_each_environment_used_the_file_of_its_format(self):
        names = rf.artifacts(VERSION)
        for change in (lambda c: c.update(artifact=names["deb"]), lambda c: c.update(sha256="0" * 64), lambda c: c.update(artifact="other")):
            self.refused(lambda: self.approve(self.changed(lambda r: change(self.snaps(r)[0]))), "is not the file of that format")

    def test_a_name_of_another_format(self):
        def change(report):
            first, second = report["artifacts"][:2]
            first["format"], second["format"] = second["format"], first["format"]
        self.refused(lambda: self.approve(self.changed(change)), "not the file of that format")
        for unit in ("artifacts", "cells"):   # no environment left to contradict it
            self.refused(lambda: self.approve(self.changed(lambda r: (change(r), r.update(cells=r["cells"][:0])))), "against|did not pass|results")

    def test_missing_fields_and_wrong_types(self):
        for change in (lambda r: r.pop("cells"), lambda r: r.update(cells={}), lambda r: r["cells"][0].pop("artifact"),
                       lambda r: r["cells"][0]["checks"][0].pop("status"), lambda r: r["cells"][0]["checks"][0].update(status=True),
                       lambda r: r["cells"].append("x"), lambda r: r["artifacts"][0].update(format=None), lambda r: r.update(release=None)):
            self.refused(lambda: self.approve(self.changed(change, finish=False)), "missing or not of type|is not an object")
        self.refused(lambda: self.approve(self.changed(lambda r: r["cells"][0]["checks"][0].update(status="ok"), finish=False)), "unknown result")

    def test_the_snap_is_required_on_both_releases_of_ubuntu(self):
        self.assertLessEqual({("ubuntu", "snap"), ("ubuntu2404", "snap")}, set(self.required))

    def test_every_required_test_counts(self):
        for index, (distro, fmt) in enumerate(self.required):
            for status in ("fail", "error", "skip", None):
                def change(report):
                    if status:
                        report["cells"][index]["checks"] = [{"name": "install", "status": status, "message": ""}]
                    else:
                        del report["cells"][index]
                self.refused(lambda: self.approve(self.changed(change)), f"without approval: {fmt} on {distro}: |did not pass")

    def test_whole_report(self):
        for key, value, text in (("commit", "", "tests are of commit"), ("release", "1.2.4", "tests are of version"),
                                 ("release", "", "tests are of version")):
            self.refused(lambda: self.approve({**self.report, key: value}), text)

    def test_other_files(self):
        def change(report):
            report["artifacts"][0]["sha256"] = "0" * 64
            for cell in report["cells"]:
                if cell["artifact"] == report["artifacts"][0]["name"]:
                    cell["sha256"] = "0" * 64
        self.refused(lambda: self.approve(self.changed(change)), "is not this one")

    def test_checksum_not_checked(self):
        self.refused(lambda: self.approve(self.changed(lambda r: r["artifacts"][0]["checks"][0].update(status="skip"))), "checksum was not checked")

    def test_fewer_formats(self):
        def change(report):
            gone = report["artifacts"].pop()
            report["cells"] = [c for c in report["cells"] if c["artifact"] != gone["name"]]
        self.refused(lambda: self.approve(self.changed(change)), "not of these files")


class Command(Files):
    def run_command(self, *args):
        with (mock.patch.object(rf, "checkout", lambda: (VERSION, COMMIT)), contextlib.redirect_stdout(io.StringIO()),
              contextlib.redirect_stderr(io.StringIO()) as said):
            return rf.main([str(a) for a in args]), said.getvalue()

    def test_exit_codes(self):
        self.assertEqual(self.run_command("collect", self.built, self.dist)[0], 0)
        self.assertEqual(self.run_command("verify", self.dist)[0], 0)
        (self.dist / self.snap_file).unlink()
        code, said = self.run_command("verify", self.dist)
        self.assertEqual(code, 1)
        self.assertIn(self.snap_file, said)

    def test_the_source_is_the_one_of_the_checkout(self):
        version, commit = rf.checkout()
        self.assertRegex(version, r"^\d+\.\d+\.\d+$")
        self.assertRegex(commit, r"^[0-9a-f]{40}$")


if __name__ == "__main__":
    unittest.main()
