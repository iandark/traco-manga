"""Tests of release_test.py itself, without containers or network."""

import contextlib
import copy
import fcntl
import io
import json
import os
import shutil
import struct
import subprocess
import sys
import tempfile
import threading
import unittest
from pathlib import Path
from unittest import mock
from xml.etree import ElementTree

import release_test as rt

CONFIG = rt.load_config(rt.HERE / "matrix.toml")

# Stands in for Podman: records the calls and returns what FAKE_* says.
FAKE_ENGINE = """#!/bin/sh
echo "$*" >> "$FAKE_LOG"
case "$1" in
    image) echo "example/image@sha256:abc" ;;
    run) echo "container output"; [ -z "$FAKE_SLEEP" ] || exec sleep "$FAKE_SLEEP"; exit "${FAKE_CODE:-0}" ;;
    cp) [ -z "$FAKE_NEW" ] || cp -r "$FAKE_NEW" "$3/cache"; [ -z "$FAKE_COPY" ] || { sh -c "$FAKE_COPY" sh "$3"; exit; }
        cp "$FAKE_RESULTS" "$3/results.tsv"; echo 'PRETTY_NAME="Example 1"' > "$3/os-release" ;;
esac
"""


def tsv(**statuses):
    return "".join(f"{name.replace('_', '-')}\t{status}\t5\tmessage\n" for name, status in statuses.items())


def everything_passes(fmt, distro="debian"):
    return tsv(**{name.replace("-", "_"): "pass" for name in rt.expected_checks(CONFIG, distro, fmt)})


class Selection(unittest.TestCase):
    def test_formats_by_file_name(self):
        names = {"a_1_amd64.deb": "deb", "a.x86_64.rpm": "rpm", "a.AppImage": "appimage", "a.flatpak": "flatpak",
                 "a.snap": "snap", "a.tar.gz": "tarball", "a.tar.xz": "tarball", "a.tar.zst": "tarball", "a-SHA256SUMS": None}
        for name, fmt in names.items():
            self.assertEqual(rt.format_of(CONFIG, name), fmt, name)

    def test_lists(self):
        self.assertEqual(rt.split_list(["c,a", "b"], ["a", "b", "c"], "x"), ["a", "b", "c"])
        for everything in (None, [], [""], ["all"]):
            self.assertEqual(rt.split_list(everything, ["a", "b"], "x"), ["a", "b"])
        with self.assertRaises(rt.UsageError):
            rt.split_list(["nope"], ["a"], "x")

    def test_only_distributions_that_support_the_format(self):
        args = rt.parse_args(["list", "--format", "rpm"])
        self.assertEqual(rt.select(CONFIG, args)[1], ["fedora", "tumbleweed", "lint"])
        with self.assertRaises(rt.UsageError):
            rt.select(CONFIG, rt.parse_args(["list", "--format", "rpm", "--distro", "arch"]))

    def test_groups(self):
        args = rt.parse_args(["list", "--distro", "pre-release"])
        self.assertEqual(rt.select(CONFIG, args), (list(CONFIG["formats"]), CONFIG["groups"]["pre-release"]))
        covered = {f for d in CONFIG["groups"]["pre-release"] for f in CONFIG["distros"][d]["formats"]}
        self.assertEqual(covered, set(CONFIG["formats"]))
        self.assertLessEqual({"ubuntu", "ubuntu2404"}, set(CONFIG["groups"]["pre-release"]))   # the Snap, on both

    def test_optional_formats(self):
        def expected(names, *options):
            args = rt.parse_args(["run", *options])
            found = {rt.format_of(CONFIG, name) for name in names}
            return rt.expected_formats(CONFIG, args, rt.select(CONFIG, args)[0], found)
        others = [f for f in CONFIG["formats"] if f != "snap"]
        self.assertEqual(expected(["a.deb"]), others)                    # a release from before the Snap
        self.assertEqual(expected(["a.deb"], "--format", "all"), others)
        self.assertEqual(expected(["a.deb", "a.snap"]), [*others, "snap"])
        self.assertEqual(expected([], "--format", "snap,deb"), ["deb", "snap"])  # asked for: its absence is a failure

    def test_formats_in_virtual_machines_name_one(self):
        for spec in [*CONFIG["distros"].values(), CONFIG["lint"]["snap"]]:
            if "snap" in spec.get("formats", ["snap"]):
                self.assertIn("vm", spec)

    def test_previous_release(self):
        releases = json.dumps([{"tagName": t} for t in ("v0.1.9", "v0.1.10", "v0.2.0", "nightly")])
        with mock.patch.object(rt, "gh", lambda *_: releases):
            self.assertEqual(rt.find_previous("a/b", "0.2.0"), "v0.1.10")
            self.assertIsNone(rt.find_previous("a/b", "0.1.9"))

    def test_rejects_a_tag_that_looks_like_an_option(self):
        with self.assertRaises(rt.UsageError):
            rt.download_release(CONFIG, "a/b", "--help", ["deb"], Path("."))


class Integrity(unittest.TestCase):
    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.folder = Path(folder.name)
        (self.folder / "a.deb").write_bytes(b"content")
        self.sha = rt.sha256(self.folder / "a.deb")

    def statuses(self, sums=None, digests=None, formats=("deb",)):
        if sums is not None:
            (self.folder / "x-SHA256SUMS").write_text(sums)
        artifacts = rt.inspect_artifacts(CONFIG, self.folder, list(formats), digests or {})
        return {c["name"]: c["status"] for a in artifacts for c in a["checks"]}

    def test_matching(self):
        self.assertEqual(self.statuses(f"{self.sha}  a.deb\n", {"a.deb": f"sha256:{self.sha}"}),
                         {"checksum": "pass", "github-digest": "pass"})

    def test_tampered_file(self):
        self.assertEqual(self.statuses("0" * 64 + "  a.deb\n", {"a.deb": "sha256:0"}),
                         {"checksum": "fail", "github-digest": "fail"})

    def test_unlisted_file(self):
        self.assertEqual(self.statuses(f"{self.sha}  other.deb\n"), {"checksum": "fail"})

    def test_a_sum_of_our_own_proves_nothing(self):
        """Without another one to compare with, the file is not installed."""
        self.assertEqual(self.statuses(), {"checksum": "fail"})
        self.assertFalse(self.runnable())

    def test_the_digest_of_github_is_enough(self):
        digests = {"a.deb": f"sha256:{self.sha}"}
        self.assertEqual(self.statuses(digests=digests), {"checksum": "skip", "github-digest": "pass"})
        self.assertTrue(self.runnable(digests))
        self.assertFalse(self.runnable({"a.deb": "sha256:0"}))

    def runnable(self, digests=None):
        return rt.runnable(rt.inspect_artifacts(CONFIG, self.folder, ["deb"], digests or {})[0])

    def test_nothing_checked_is_not_runnable(self):
        self.assertFalse(rt.runnable({"sha256": self.sha, "checks": [rt.result("checksum", "skip")]}))

    def test_missing_format(self):
        self.assertEqual(self.statuses(formats=["rpm"]), {"present": "fail"})


class Results(unittest.TestCase):
    def by_name(self, text, problem=""):
        checks = rt.parse_results(text, ["install", "launch", "residue"], problem)
        return {c["name"]: c["status"] for c in checks}, rt.verdict(checks)

    def test_checks_after_a_failure_are_skipped(self):
        self.assertEqual(self.by_name(tsv(install="fail")),
                         ({"install": "fail", "launch": "skip", "residue": "skip"}, "fail"))

    def test_silent_end_is_an_error(self):
        statuses, verdict = self.by_name(tsv(install="pass"))
        self.assertEqual((statuses["container"], verdict), ("error", "error"))

    def test_no_results_is_an_error(self):
        self.assertEqual(self.by_name("")[1], "error")

    def test_unreadable_result_is_an_error(self):
        self.assertEqual(self.by_name("garbage\n")[1], "error")

    def test_a_repeated_result_does_not_hide_a_failure(self):
        for order in ("fail", "pass"), ("pass", "fail"):
            text = "".join(tsv(install=status) for status in order) + tsv(launch="pass", residue="pass")
            statuses, verdict = self.by_name(text)
            self.assertEqual((statuses["install"], statuses["container"], verdict), ("fail", "error", "error"))

    def test_origin_of_a_problem(self):
        origins = [rt.origin(rt.result(*check)) for check in
                   (("install", "fail"), ("launch", "fail"), ("launch", "error"), ("lint", "warn"))]
        self.assertEqual(origins, ["packaging", "application", "test environment", "linter"])

    def test_skipped_is_not_passed(self):
        self.assertEqual(rt.verdict([rt.result("a", "skip")]), "skip")


class Reports(unittest.TestCase):
    def report(self, distro="debian", **changes):
        cell = {"distro": distro, "distro_name": "Debian", "os": "Debian 13", "image": "i", "format": "deb",
                "artifact": "a.deb", "sha256": "f" * 64, "arch": "x86_64", "log": "", "screenshots": [], "seconds": 1,
                "status": "pass", "checks": [rt.result("install", "pass")]}
        artifact = {"name": "a.deb", "format": "deb", "sha256": "f" * 64, "size": 1,
                    "checks": [rt.result("checksum", "pass")]}
        return {"release": "v1.0.0", "source": "s", "started": "2026-01-01T00:00:00Z", "seconds": 1, "engine": "podman", "commit": "",
                "formats": ["deb"], "distros": [distro], "artifacts": [artifact], "cells": [cell], **changes}

    def test_passes(self):
        merged = rt.merge(CONFIG, [self.report()], ["deb"], ["debian"])
        self.assertEqual(merged["status"], "pass")

    def test_job_without_report_is_an_error(self):
        merged = rt.merge(CONFIG, [self.report()], ["deb"], ["ubuntu", "debian"])
        self.assertEqual([(c["distro"], c["status"]) for c in merged["cells"]], [("ubuntu", "error"), ("debian", "pass")])
        self.assertEqual(merged["status"], "fail")

    def test_nothing_tested_is_a_failure(self):
        report = self.report(cells=[], artifacts=[])
        rt.finish(CONFIG, report)
        self.assertEqual(report["status"], "fail")

    def test_file_replaced_between_jobs(self):
        other = self.report("ubuntu")
        other["artifacts"][0]["sha256"] = "0" * 64
        self.assertEqual(rt.merge(CONFIG, [self.report(), other], ["deb"], ["debian", "ubuntu"])["status"], "fail")

    def test_integrity_failure_survives_in_any_order(self):
        failed = self.report("ubuntu")
        failed["artifacts"][0]["checks"] = [rt.result("checksum", "fail", "bad")]
        for order in ([self.report(), failed], [failed, self.report()]):
            merged = rt.merge(CONFIG, order, ["deb"], ["debian", "ubuntu"])
            self.assertEqual(([c["status"] for c in merged["artifacts"][0]["checks"]], merged["status"]),
                             (["fail"], "fail"))

    def test_unverified_is_not_turned_into_failed(self):
        unverified = self.report()
        unverified["artifacts"][0]["checks"] = [rt.result("checksum", "skip")]
        merged = rt.merge(CONFIG, [unverified, self.report("ubuntu")], ["deb"], ["debian", "ubuntu"])
        self.assertEqual(merged["artifacts"][0]["checks"][0]["status"], "pass")
        merged = rt.merge(CONFIG, [unverified], ["deb"], ["debian"])
        self.assertEqual((merged["artifacts"][0]["checks"][0]["status"], merged["status"]), ("skip", "pass"))

    def test_merging_drops_the_limits_of_each_computer(self):
        limits = {"jobs": 5, "vm_jobs": 1, "together": True, "observed": {"containers": 4, "machines": 1}, "prepared": 7_000_000, "cache": True}
        one = self.report(**limits)
        rt.finish(CONFIG, one)
        text = rt.to_markdown(CONFIG, one)
        for line in ("- Limit at the same time: 5 containers, 1 virtual machines", "- Most seen at the same time: 4 containers, 1 virtual machines",
                     "- Received before them, to prepare the Flatpak runtimes: 7 MB"):
            self.assertIn(line + "\n", text)
        merged = rt.merge(CONFIG, [one, self.report("ubuntu", **limits)], one["formats"], ["debian", "ubuntu"])
        self.assertNotIn("at the same time", rt.to_markdown(CONFIG, merged))

    def test_merging_does_not_change_the_reports(self):
        first, failed = self.report(), self.report("ubuntu")
        failed["artifacts"][0]["checks"] = [rt.result("checksum", "fail")]
        rt.merge(CONFIG, [first, failed], ["deb"], ["debian", "ubuntu"])
        self.assertEqual(first["artifacts"][0]["checks"], [rt.result("checksum", "pass")])

    def without_snap(self):
        """The report of a run that expected a Snap and did not find it."""
        report = self.report("ubuntu2404", release="v0.1.3", formats=["deb", "snap"])
        report["artifacts"].append(rt.missing_artifact("snap", "gone"))
        return report

    def merge_files(self, reports, *options, finished=True):
        """The merge command, from files: exit code, report and the other two outputs."""
        reports = copy.deepcopy(reports)
        for report in reports if finished else ():
            rt.finish(CONFIG, report)
        with tempfile.TemporaryDirectory() as folder, contextlib.redirect_stderr(io.StringIO()):
            for number, report in enumerate(reports):
                path = Path(folder, "in", str(number), "report.json")
                path.parent.mkdir(parents=True)
                path.write_text(json.dumps(report))
            out = Path(folder, "out")
            code = rt.main(["merge", f"{folder}/in", "--output", str(out), "--distro", "debian,ubuntu", *options])
            return code, *(Path(out, name).read_text() for name in ("report.json", "report.md", "junit.xml"))

    def missing(self, text):
        return [(a["format"], [(c["name"], c["status"]) for c in a["checks"]])
                for a in json.loads(text)["artifacts"] if not a["sha256"]]

    def five_formats(self):
        """A release from before the Snap, complete, in Debian and Ubuntu."""
        report = self.report(release="v0.1.3", formats=["deb", "rpm", "appimage", "flatpak", "tarball"], distros=["debian", "ubuntu"])
        report["artifacts"] = [{**report["artifacts"][0], "name": f"a.{f}", "format": f} for f in report["formats"]]
        report["cells"] = [{**report["cells"][0], "distro": d, "format": f, "artifact": f"a.{f}"}
                           for d in report["distros"] for f in report["formats"] if rt.supports(CONFIG, d, f)]
        return report

    def test_merge_requires_the_formats_asked_for(self):
        for formats in ("deb,snap", "snap"):
            code, report, markdown, junit = self.merge_files([self.five_formats()], "--format", formats)
            self.assertEqual((code, self.missing(report)), (1, [("snap", [("present", "fail")])]), formats)
            self.assertIn("(no snap artifact)", markdown.split("## Problems")[1])
            suite = ElementTree.fromstring(junit).find("testsuite[@name='artifact.snap']")
            self.assertEqual(suite.get("failures"), "1")

    def test_merge_keeps_a_missing_format_in_any_order(self):
        with_snap = self.five_formats()
        with_snap["formats"].append("snap")
        with_snap["artifacts"].append({**with_snap["artifacts"][0], "name": "a.snap", "format": "snap"})
        for others in ([], [self.five_formats()], [with_snap]):   # with_snap: one job had it, another did not
            outcomes = []
            for order in ([self.without_snap(), *others], [*others, self.without_snap()]):
                code, report, *_ = self.merge_files(order, "--distro", "debian,ubuntu,ubuntu2404")
                self.assertEqual(code, 1)
                self.assertIn(("snap", [("present", "fail")]), self.missing(report))
                outcomes.append((json.loads(report)["summary"], self.missing(report)))
            self.assertEqual(outcomes[0], outcomes[1])

    def test_merge_of_a_declared_format_without_an_artifact(self):
        report = self.five_formats()
        report["formats"].append("snap")
        code, merged, *_ = self.merge_files([report])
        self.assertEqual((code, self.missing(merged)), (1, [("snap", [("present", "fail")])]))

    def test_merge_of_an_old_release_does_not_ask_for_the_snap(self):
        for options in ([], ["--format", "all"]):
            code, report, *_ = self.merge_files([self.five_formats()], *options)
            self.assertEqual((code, self.missing(report)), (0, []))

    def test_merge_of_the_whole_matrix_keeps_every_result(self):
        """One report per distribution, the six formats, 13 cells with warnings."""
        base, formats = self.report(), list(CONFIG["formats"])
        artifacts = [{**base["artifacts"][0], "name": f"a.{f}", "format": f} for f in formats]
        pairs = [(d, f) for d in [*CONFIG["distros"], rt.LINT] for f in formats if rt.supports(CONFIG, d, f)]
        cells = [{**base["cells"][0], "distro": d, "format": f, "artifact": f"a.{f}",
                  "status": "warn" if i < 13 else "pass", "checks": [rt.result("install", "warn" if i < 13 else "pass")]}
                 for i, (d, f) in enumerate(pairs)]
        reports = [self.report(formats=formats, distros=[d], artifacts=artifacts, cells=[c for c in cells if c["distro"] == d])
                   for d in dict(pairs)]
        for order in (reports, reports[::-1]):
            code, merged, *_ = self.merge_files(order, "--distro", "all")
            self.assertEqual((code, json.loads(merged)["summary"]), (0, {"pass": 27, "warn": 13, "fail": 0, "error": 0, "skip": 0}))
            self.assertEqual(len(json.loads(merged)["cells"]), len(pairs))

    def test_merge_requires_the_formats_that_are_not_optional(self):
        report = self.five_formats()
        report["artifacts"] = [a for a in report["artifacts"] if a["format"] != "rpm"]
        code, merged, *_ = self.merge_files([report])
        self.assertEqual((code, self.missing(merged)), (1, [("rpm", [("present", "fail")])]))

    def refused(self, reports, text, *options, finished=True):
        """The merge ends with the code of an invalid use, and without a report."""
        with mock.patch.object(rt, "log") as said:
            with self.assertRaises(FileNotFoundError):
                self.merge_files(reports, *options, finished=finished)
        self.assertRegex(" ".join(str(call) for call in said.call_args_list), text)

    def test_merge_refuses_reports_of_different_sources(self):
        """The same files, declared of two commits: the first one would speak for both."""
        for key, value in (("commit", "b" * 40), ("release", "v1.0.1")):
            self.refused([self.report(), self.report("ubuntu", **{key: value})], f"not of the same {key}")

    def test_merge_refuses_two_results_for_one_environment(self):
        failed = self.report()
        failed["cells"][0].update(status="fail", checks=[rt.result("install", "fail")])
        for order in ([self.report(), failed], [failed, self.report()], [self.report(), self.report()]):
            self.refused(order, "More than one result for: deb on debian")

    def test_merge_accepts_attempts_of_the_same_run(self):
        """What GitHub reuses of an earlier attempt has another date and nothing else to tell it."""
        code, merged, *_ = self.merge_files([self.report(), self.report("ubuntu", started="2026-01-02T00:00:00Z")], "--format", "deb")
        self.assertEqual((code, json.loads(merged)["started"]), (0, "2026-01-01T00:00:00Z"))

    def test_merge_refuses_a_report_that_contradicts_itself(self):
        for change in (lambda r: r.update(status="fail"), lambda r: r["cells"][0].update(status="warn"),
                       lambda r: r["summary"].update({"pass": 9}), lambda r: r["cells"][0].update(artifact="b.deb"),
                       lambda r: r.update(cells=r["cells"] * 2), lambda r: r.pop("cells")):
            report = self.report()
            rt.finish(CONFIG, report)
            change(report)
            self.refused([report], "Error: ", finished=False)

    def test_a_new_release_has_every_format_even_if_nothing_mentions_the_snap(self):
        """By its version, and not by what is found: somebody could have removed every reference."""
        for release, missing in (("v0.1.3", []), ("v0.1.4", ["snap"]), ("0.1.4", [])):   # the last one: local files
            report = {**self.five_formats(), "release": release}
            code, merged, *_ = self.merge_files([report])
            self.assertEqual(([fmt for fmt, _ in self.missing(merged)], code), (missing, int(bool(missing))), release)

    def test_untested_scenarios_are_always_listed(self):
        merged = rt.merge(CONFIG, [self.report()], ["deb"], ["debian"])
        text = rt.to_markdown(CONFIG, merged)
        for scenario in ("FUSE", "portals", "Wayland", "GPU", "Suwayomi-Server"):
            self.assertIn(scenario, text.split("## Not covered")[1].split("## Details")[0])

    def test_markdown_escapes_log_text(self):
        report = self.report()
        report["cells"][0]["checks"] = [rt.result("install", "fail", "<img src=x> | `code`")]
        rt.finish(CONFIG, report)
        text = rt.to_markdown(CONFIG, report)
        self.assertNotIn("<img", text)
        self.assertIn("\\|", text)

    def test_junit_counts(self):
        report = self.report()
        report["cells"][0]["checks"] = [rt.result("a", "fail", "bad \x1b[0m"), rt.result("b", "skip", "why"),
                                        rt.result("c", "error", "x"), rt.result("d", "warn", "careful")]
        rt.finish(CONFIG, report)
        suite = ElementTree.fromstring(rt.to_junit(report, Path("."))).find("testsuite[@name='debian.deb']")
        self.assertEqual([suite.get(k) for k in ("tests", "failures", "errors", "skipped")], ["4", "1", "1", "1"])


class Screenshots(unittest.TestCase):
    def test_converts_the_framebuffer(self):
        header = struct.pack(">6I", 100, 7, 2, 24, 2, 1).ljust(100, b"\0")
        png = rt.xwd_to_png(header + b"\x01\x02\x03\x00\x04\x05\x06\x00")
        self.assertEqual(png, rt.write_png(2, 1, b"\x03\x02\x01\x06\x05\x04"))


class Run(unittest.TestCase):
    """The whole "run" command, with a fake container engine."""

    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.root = Path(folder.name)
        for name in ("bin", "artifacts"):
            (self.root / name).mkdir()
        engine = self.root / "bin" / "podman"
        engine.write_text(FAKE_ENGINE)
        engine.chmod(0o755)
        (self.root / "artifacts" / "traco_1.2.3_amd64.deb").write_bytes(b"deb")
        self.environment = {}
        self.memory = 27000, 32000

    def run_command(self, results, sleep="", *extra, fmt="deb", distro="debian", upgrade=False):
        (self.root / "results").write_text(results)
        if not list((self.root / "artifacts").glob("*SHA256SUMS")):
            self.write_sums()
        environment = {"PATH": f"{self.root}/bin:{os.environ['PATH']}", "FAKE_LOG": str(self.root / "calls"),
                       "FAKE_RESULTS": str(self.root / "results"), "FAKE_SLEEP": sleep,
                       "BUILD_TEST_ROOT": "", "FAKE_NEW": "", "FAKE_COPY": "", **self.environment}
        with (mock.patch.dict(os.environ, environment), mock.patch.object(rt.platform, "machine", lambda: "x86_64"),
              mock.patch.object(rt, "memory", lambda: self.memory),
              contextlib.redirect_stderr(io.StringIO())):
            code = rt.main(["run", "--artifacts", str(self.root / "artifacts"), "--format", fmt, "--distro", distro,
                            "--output", str(self.root / "out"), *([] if upgrade else ["--no-upgrade"]), *extra])
        return code, json.loads((self.root / "out" / "report.json").read_text())

    def write_sums(self):
        files = list((self.root / "artifacts").iterdir())
        (self.root / "artifacts" / "SHA256SUMS").write_text("".join(f"{rt.sha256(f)}  {f.name}\n" for f in files))

    def calls(self, command):
        return [line for line in (self.root / "calls").read_text().splitlines() if line.startswith(command)]

    def test_success(self):
        code, report = self.run_command(everything_passes("deb"))
        self.assertEqual((code, report["status"], report["release"]), (0, "pass", "1.2.3"))
        self.assertEqual(report["cells"][0]["os"], "Example 1")
        for name in ("report.md", "junit.xml", report["cells"][0]["log"]):
            self.assertTrue((self.root / "out" / name).is_file(), name)
        self.assertEqual(len(self.calls("rm ")), 1)

    def test_failure_returns_non_zero(self):
        code, report = self.run_command(tsv(environment="pass", metadata="pass", install="fail"))
        self.assertEqual((code, report["cells"][0]["status"]), (1, "fail"))

    def test_timeout_is_an_error_and_cleans_up(self):
        code, report = self.run_command("", "5", "--timeout", "1")
        self.assertEqual(code, 1)
        self.assertIn("Timed out", json.dumps(report))
        self.assertEqual((len(self.calls("kill ")), len(self.calls("rm "))), (1, 1))

    def test_refuses_to_mix_with_old_results(self):
        self.run_command(everything_passes("deb"))
        with contextlib.redirect_stderr(io.StringIO()):
            self.assertEqual(rt.main(["run", "--artifacts", str(self.root), "--output", str(self.root / "out"),
                                      "--no-upgrade"]), 2)

    def test_only_one_run_owns_the_folder(self):
        out = self.root / "out"
        lock = rt.reserve(out)
        with contextlib.redirect_stderr(io.StringIO()) as said:
            self.assertEqual(rt.main(["run", "--artifacts", str(self.root / "artifacts"), "--output", str(out), "--no-upgrade"]), 2)
        self.assertIn("in use by another run", said.getvalue())
        self.assertEqual(list(out.iterdir()), [])
        self.assertFalse((self.root / "calls").exists() and self.calls("run "))
        os.close(lock)
        self.assertEqual(self.run_command(everything_passes("deb"))[0], 0)   # free again

    def test_simultaneous_runs(self):
        """Two processes and one folder: one of them owns it, and its results are only its own."""
        self.release("deb")
        environment = {**os.environ, "PATH": f"{self.root}/bin:{os.environ['PATH']}", "FAKE_LOG": str(self.root / "calls"),
                       "FAKE_RESULTS": str(self.root / "results"), "FAKE_SLEEP": "1", "FAKE_NEW": "", "FAKE_COPY": "",
                       "BUILD_TEST_ROOT": ""}
        (self.root / "results").write_text(everything_passes("deb"))
        for names, codes in ((["same", "same"], [0, 2]), (["a", "b"], [0, 0])):
            runs = [subprocess.Popen([sys.executable, rt.__file__, "run", "--artifacts", self.root / "artifacts", "--format", "deb",
                                      "--distro", "debian", "--no-upgrade", "--output", self.root / name],
                                     env=environment, stderr=subprocess.DEVNULL) for name in names]
            self.assertEqual(sorted(run.wait(60) for run in runs), codes)
            for name in names:
                self.assertEqual(len(json.loads((self.root / name / "report.json").read_text())["cells"]), 1)
                self.assertEqual(len(list((self.root / name / "logs").iterdir())), 1)

    def test_automatic_folders_never_repeat(self):
        with mock.patch.object(rt.time, "strftime", lambda _: "20260101-000000"):
            names = [rt.new_folder(self.root / "results").name for _ in range(3)]
        self.assertEqual(names, ["20260101-000000", "20260101-000000-2", "20260101-000000-3"])

    def test_tampered_file_is_never_installed(self):
        (self.root / "artifacts" / "SHA256SUMS").write_text("0" * 64 + "  traco_1.2.3_amd64.deb\n")
        code, report = self.run_command(everything_passes("deb"))
        calls = self.root / "calls"
        self.assertEqual((code, report["status"]), (1, "fail"))
        self.assertEqual(self.calls("run ") if calls.exists() else [], [])
        self.assertEqual([(c["status"], c["checks"][0]["name"]) for c in report["cells"]], [("skip", "integrity")])

    def test_snap_runs_in_a_virtual_machine(self):
        (self.root / "artifacts" / "traco-v1.2.3-x86_64.snap").write_bytes(b"snap")
        code, report = self.run_command(everything_passes("snap", "ubuntu"), fmt="snap", distro="ubuntu")
        self.assertEqual((code, report["status"]), (0, "pass"))
        run = self.calls("run ")[0]
        for wanted in ("--device /dev/kvm", "VM_RELEASE=26.04", "VM_COPY=/artifact /cache.sh /guest.sh /work", "sh /guest.sh test snap /artifact/"):
            self.assertIn(wanted, run)
        mounts = [word for word in run.split() if word.startswith("/") and word.count(":") == 2]
        self.assertEqual(len(mounts), 7)
        self.assertTrue(all(m.endswith(":ro") for m in mounts))

    def run_snap(self, results, **options):
        (self.root / "artifacts" / "traco-v1.2.3-x86_64.snap").write_bytes(b"snap")
        shutil.rmtree(self.root / "out", ignore_errors=True)
        code, report = self.run_command(results, fmt="snap", distro="ubuntu", **options)
        return code, report["cells"][0]

    def test_the_snap_needs_all_its_checks_approved(self):
        """In the environment itself, not only right before publishing."""
        checks = CONFIG["snap"]["checks"]
        self.assertEqual((len(checks), len(set(checks))), (18, 18))
        for distro in ("ubuntu", "ubuntu2404"):
            self.assertEqual(rt.expected_checks(CONFIG, distro, "snap"), checks)
            self.assertTrue(rt.tests_server(CONFIG, distro, "snap"))
        self.assertEqual(set(checks), {*rt.COMMON, "server", "confinement", "wayland"})
        with mock.patch.object(rt, "download_previous", lambda *_: {}):
            code, cell = self.run_snap(everything_passes("snap", "ubuntu"), upgrade=True)
            self.assertEqual((code, cell["status"], len(cell["checks"])), (0, "pass", 18))
            for name in checks:
                for status in ("skip", "warn", "n/a", None):
                    lines = [f"{n}\t{status if n == name else 'pass'}\t5\t\n" for n in checks if n != name or status]
                    code, cell = self.run_snap("".join(lines), upgrade=True)
                    self.assertEqual(code, 1, (name, status))
                    self.assertIn(cell["status"], rt.BLOCKING)

    def test_who_leaves_the_upgrade_out_still_sees_the_rest(self):
        lines = "".join(f"{n}\t{'skip' if n == 'upgrade' else 'pass'}\t5\t\n" for n in CONFIG["snap"]["checks"])
        self.assertEqual(self.run_snap(lines)[0], 0)
        self.assertEqual(self.run_snap(lines.replace("wayland\tpass", "wayland\tskip"))[0], 1)

    def test_other_formats_keep_what_containers_cannot_do(self):
        self.release("appimage")
        skipped = everything_passes("appimage").replace("fuse\tpass", "fuse\tskip").replace("upgrade\tpass", "upgrade\tskip")
        with mock.patch.object(rt, "download_previous", lambda *_: {}):
            code, report = self.run_command(skipped, fmt="appimage", upgrade=True)
        self.assertEqual((code, report["cells"][0]["status"]), (0, "pass"))

    def test_what_the_environment_saw_of_the_computer(self):
        self.environment["FAKE_COPY"] = 'cp "$FAKE_RESULTS" "$1/results.tsv"; echo "2 processors, 900 of 4096 MiB" > "$1/computer"'
        _, report = self.run_command(everything_passes("deb"))
        self.assertEqual(report["cells"][0]["computer"], "2 processors, 900 of 4096 MiB")
        self.assertIn("- Seen from inside: 2 processors", (self.root / "out" / "report.md").read_text())

    def test_virtual_machine_with_the_processors_there_are(self):
        for there, used in ((2, 2), (24, 4)):
            with mock.patch.object(rt.os, "cpu_count", lambda: there):
                self.assertIn(f"VM_CPUS={used}", rt.vm_options(CONFIG, mock.Mock(), "26.04", {}, []))

    def test_virtual_machine_that_does_not_start_is_an_error(self):
        """125 is what Podman says without the device, and vm.sh when the machine does not get ready."""
        (self.root / "artifacts" / "traco-v1.2.3-x86_64.snap").write_bytes(b"snap")
        self.environment = {"FAKE_CODE": "125"}
        code, report = self.run_command("", fmt="snap", distro="ubuntu")
        self.assertEqual((code, report["status"], report["cells"][0]["status"]), (1, "fail", "error"))
        self.assertEqual({c["status"] for c in report["cells"][0]["checks"]}, {"error", "skip"})
        self.assertTrue((self.root / "out" / report["cells"][0]["log"]).is_file())

    def test_missing_snap_only_fails_when_asked_for(self):
        code, report = self.run_command(everything_passes("deb"), fmt="deb,snap")
        self.assertEqual((code, report["status"]), (1, "fail"))

    def release(self, *formats, listed=()):
        """Files of these formats, with a SHA256SUMS that also lists the names in `listed`."""
        names = {"deb": "traco_1.2.3_amd64.deb", "rpm": "traco-1.2.3-1.x86_64.rpm", "appimage": "traco-v1.2.3.AppImage",
                 "flatpak": "traco-v1.2.3.flatpak", "tarball": "traco-v1.2.3.tar.gz", "snap": "traco-v1.2.3.snap"}
        sums = "".join(f"{'0' * 64}  {names[f]}\n" for f in listed)
        for fmt in formats:
            path = self.root / "artifacts" / names[fmt]
            path.write_bytes(fmt.encode())
            sums += f"{rt.sha256(path)}  {path.name}\n"
        (self.root / "artifacts" / "traco-v1.2.3-SHA256SUMS").write_text(sums)

    def test_snap_listed_in_the_sums_must_be_there(self):
        self.release("deb", "rpm", "appimage", "flatpak", "tarball", listed=["snap"])
        for fmt in ("", "all", "deb,snap"):
            with self.subTest(fmt):
                shutil.rmtree(self.root / "out", ignore_errors=True)
                code, report = self.run_command(everything_passes("deb") + tsv(fuse="pass", sandbox="pass"), fmt=fmt)
                missing = [a for a in report["artifacts"] if not a["sha256"]]
                self.assertEqual([(a["format"], a["status"]) for a in missing], [("snap", "fail")])
                self.assertEqual([(c["name"], c["status"]) for c in missing[0]["checks"]], [("present", "fail")])
                self.assertIn("SHA256SUMS", missing[0]["checks"][0]["message"])
                self.assertEqual((code, report["status"]), (1, "fail"))
                self.assertIn("(no snap artifact)", (self.root / "out" / "report.md").read_text().split("## Problems")[1])
                suite = ElementTree.parse(self.root / "out" / "junit.xml").find("testsuite[@name='artifact.snap']")
                self.assertEqual(suite.get("failures"), "1")

    def test_old_release_without_snap_is_complete(self):
        self.release("deb", "rpm", "appimage", "flatpak", "tarball")
        code, report = self.run_command(everything_passes("deb") + tsv(fuse="pass", sandbox="pass"), fmt="")
        self.assertEqual((code, report["status"], len(report["artifacts"])), (0, "pass", 5))
        self.assertNotIn("snap", report["formats"])

    def test_formats_not_selected_are_not_required(self):
        self.release("deb", listed=["snap"])
        self.assertEqual(self.run_command(everything_passes("deb"), fmt="deb")[0], 0)

    def test_upgrade_requested_or_not(self):
        self.run_command(everything_passes("deb"))   # with --no-upgrade
        self.assertIn("--env RT_UPGRADE= ", self.calls("run ")[0])
        (self.root / "calls").unlink()
        shutil.rmtree(self.root / "out")
        previous = self.root / "old.deb"
        for found in ({}, {"deb": previous}):
            with mock.patch.object(rt, "download_previous", lambda *_, found=found: found):
                self.run_command(everything_passes("deb"), upgrade=True)
            run = self.calls("run ")[0]
            self.assertIn("--env RT_UPGRADE=1 ", run)
            self.assertEqual("RT_PREVIOUS=/previous/old.deb" in run, bool(found))
            (self.root / "calls").unlink()
            shutil.rmtree(self.root / "out")

    def test_home_is_never_mounted(self):
        self.run_command(everything_passes("deb"))
        mounts = [word for word in self.calls("run ")[0].split() if word.count(":") == 2 and word.startswith("/")]
        self.assertEqual(len(mounts), 7)  # guest.sh, cache/guest.sh, the artifact, the sample CBZ, CBR, PDF and damaged PDF
        self.assertTrue(all(m.endswith(":ro") for m in mounts))

    def use_cache(self):
        """A cache, and one download that every environment leaves for it."""
        new = self.root / "new" / "packages" / "example-1-x86_64"
        new.mkdir(parents=True)
        (new / "file").write_text("package")
        (new / "link").symlink_to("/etc/passwd")
        (self.root / "new" / "elsewhere").write_text("not a download")
        self.environment = {"BUILD_TEST_ROOT": str(self.root / "kept"), "FAKE_NEW": str(self.root / "new")}
        return self.root / "kept"

    def test_cache_is_read_only_and_keeps_what_is_new(self):
        kept = self.use_cache()
        code, report = self.run_command(everything_passes("deb"))
        self.assertEqual((code, report["cache"]), (0, True))
        self.assertIn(f"{kept}/shared:/cache:ro", self.calls("run ")[0])
        self.assertIn("CACHE_DIR=/cache", self.calls("run ")[0])
        self.assertEqual([str(p.relative_to(kept / "shared")) for p in (kept / "shared").rglob("*") if not p.is_dir()],
                         ["packages/example-1-x86_64/file"])
        self.assertEqual(list((kept / "workspaces").iterdir()), [])

    def copy_that_fails(self, script):
        """The copy brings what the script leaves in $1, and fails."""
        self.environment["FAKE_COPY"] = f'cd "$1"; {script}; echo "no space left" >&2; exit 1'
        kept = self.use_cache_folder()
        code, report = self.run_command(everything_passes("deb"))
        self.assertEqual([p for p in (kept / "shared").rglob("*") if not p.is_dir()], [])   # never half a download
        cell = report["cells"][0]
        self.assertIn("no space left", cell["collection"])
        self.assertIn("- Collection: ", (self.root / "out" / "report.md").read_text())
        return code, cell

    def use_cache_folder(self):
        kept, copy = self.root / "kept", self.environment["FAKE_COPY"]
        self.use_cache()
        self.environment["FAKE_COPY"] = copy
        return kept

    def test_copy_that_fails_before_the_results(self):
        code, cell = self.copy_that_fails("true")
        self.assertEqual((code, cell["status"]), (1, "error"))
        self.assertIn("Could not copy all the results: no space left", json.dumps(cell["checks"]))

    def test_copy_that_fails_after_the_results(self):
        """Whole and with their sums, they count, even if the downloads were lost."""
        code, cell = self.copy_that_fails('cp "$FAKE_RESULTS" results.tsv; sha256sum results.tsv > results.sums; echo complete >> results.sums')
        self.assertEqual((code, cell["status"]), (0, "pass"))
        self.assertIn("The results are whole", cell["collection"])

    def test_results_that_cannot_be_trusted(self):
        save = 'cp "$FAKE_RESULTS" results.tsv; echo x > open.xwd; sha256sum results.tsv open.xwd > results.sums'
        for what, script, known in (
                ("half of the results", f"{save}; echo complete >> results.sums; echo damaged > results.tsv", False),
                ("a missing screenshot", f"{save}; echo complete >> results.sums; rm open.xwd", True),
                ("half of the list", save, False),
                ("no list", f"{save}; rm results.sums", False)):
            with self.subTest(what):
                code, cell = self.copy_that_fails(script)
                self.assertEqual((code, cell["status"], cell["screenshots"]), (1, "error", []))
                self.assertEqual(any(c["status"] == "pass" for c in cell["checks"]), known)   # what is whole is still shown
                for name in ("out", "new", "kept"):
                    shutil.rmtree(self.root / name)

    def test_nothing_is_kept_from_a_container_that_was_stopped(self):
        kept = self.use_cache()
        self.environment["FAKE_CODE"] = "125"   # a machine that did not send everything
        self.assertEqual(self.run_command(everything_passes("deb"))[0], 1)
        del self.environment["FAKE_CODE"]
        shutil.rmtree(self.root / "out")
        self.assertEqual(self.run_command(everything_passes("deb"), "5", "--timeout", "1")[0], 1)
        self.assertEqual([p for p in (kept / "shared").rglob("*") if not p.is_dir()], [])

    def test_without_cache(self):
        kept = self.use_cache()
        for number, options in enumerate((["--no-cache"], [])):
            if not options:
                self.environment["BUILD_TEST_ROOT"] = ""
            code, report = self.run_command(everything_passes("deb"), "", *options)
            self.assertEqual((code, report["cache"]), (0, False))
            self.assertNotIn("/cache:ro", self.calls("run ")[number])
            shutil.rmtree(self.root / "out")
        self.assertFalse(kept.exists())

    def test_virtual_machine_only_gets_what_it_can_use(self):
        kept = self.use_cache()
        for name in ("packages/ubuntu-26.04-x86_64", "packages/ubuntu-24.04-x86_64", "packages/debian-13-x86_64", "snaps", "flatpak"):
            (kept / "shared" / name).mkdir(parents=True)
        (self.root / "artifacts" / "traco-v1.2.3-x86_64.snap").write_bytes(b"snap")
        self.run_command(everything_passes("snap", "ubuntu"), fmt="snap", distro="ubuntu")
        mounts = [w.split(":")[1] for w in self.calls("run ")[0].split() if w.startswith(str(kept))]
        self.assertEqual([m for m in mounts if m.startswith("/cache")], ["/cache/packages/ubuntu-26.04-x86_64", "/cache/snaps"])

    def test_runtimes_are_downloaded_once_before_the_flatpaks(self):
        kept = self.use_cache()
        self.release("flatpak")
        (self.root / "artifacts" / "traco-v1.2.3.flatpak").write_bytes(b"\0\nruntime=org.gnome.Platform/x86_64/50\nsdk=x\n")
        (self.root / "artifacts" / "traco-v1.2.3-SHA256SUMS").unlink()
        code, report = self.run_command(everything_passes("flatpak"), fmt="flatpak", distro="debian,fedora,arch")
        self.assertEqual((code, report["prepared"]), (0, None))
        self.assertIn("to prepare the Flatpak runtimes: unknown", (self.root / "out" / "report.md").read_text())
        runs = self.calls("run ")
        self.assertEqual(len(runs), 4)
        self.assertIn("/tools/fetch-flatpak.sh org.gnome.Platform/x86_64/50", runs[0])
        self.assertIn(f"{kept}/shared/flatpak:/flatpak", runs[0])
        self.assertFalse(any(":/flatpak" in run for run in runs[1:]))
        self.assertTrue((kept / "shared/packages/example-1-x86_64/file").is_file())

    def test_traffic_of_the_runtimes_is_counted_apart(self):
        self.use_cache()
        self.release("flatpak")
        self.environment["FAKE_COPY"] = 'cp "$FAKE_RESULTS" "$1/results.tsv"; echo 3000000 > "$1/received"'
        _, report = self.run_command(everything_passes("flatpak"), fmt="flatpak", distro="debian,fedora")
        self.assertEqual((report["prepared"], [c["received"] for c in report["cells"]]), (3_000_000, [3_000_000] * 2))
        text = (self.root / "out" / "report.md").read_text()
        self.assertIn("- Received by the environments: 6 MB", text)
        self.assertIn("to prepare the Flatpak runtimes: 3 MB", text)

    def test_runtimes_whose_copy_failed_are_not_kept(self):
        kept = self.use_cache()
        self.release("flatpak")
        self.environment["FAKE_COPY"] = 'echo 5 > "$1/received"; exit 1'
        _, report = self.run_command(everything_passes("flatpak"), fmt="flatpak", distro="debian")
        self.assertIsNone(report["prepared"])
        self.assertEqual([p for p in (kept / "shared").rglob("*") if not p.is_dir()], [])

    def test_downloads_of_the_server_do_not_compete(self):
        running, most, lock = {"server": 0, "all": 0}, {"server": 0, "all": 0}, threading.Lock()
        original = rt.run_cell

        def run_cell(config, engine, distro, artifact, *rest):
            kinds = ["all"] + ["server"] * ("server" in rt.expected_checks(config, distro, artifact["format"]))
            with lock:
                for kind in kinds:
                    running[kind] += 1
                    most[kind] = max(most[kind], running[kind])
            try:
                return original(config, engine, distro, artifact, *rest)
            finally:
                with lock:
                    for kind in kinds:
                        running[kind] -= 1

        with mock.patch.object(rt, "run_cell", run_cell):
            self.run_command(everything_passes("deb"), "0.3", "--jobs", "3", distro="debian,mint,ubuntu,ubuntu2404")
        self.assertEqual(most, {"server": 1, "all": 3})

    def test_jobs(self):
        _, report = self.run_command(everything_passes("deb"), "", "--jobs", "3", "--vm-jobs", "2")
        self.assertEqual((report["jobs"], report["vm_jobs"]), (3, 0))   # no Snap here, so no machine
        self.assertEqual(report["observed"], {"containers": 1, "machines": 0})
        text = (self.root / "out" / "report.md").read_text()
        self.assertIn("- Limit at the same time: 3 containers, 0 virtual machines\n", text)
        self.assertIn("- Most seen at the same time: 1 containers, 0 virtual machines\n", text)
        self.assertIn("- Received by the environments: 0 MB", text)
        self.assertNotIn("to prepare", text)
        for option in ("--jobs", "--vm-jobs"):
            with contextlib.redirect_stderr(io.StringIO()):
                self.assertEqual(rt.main(["run", "--artifacts", str(self.root / "artifacts"), option, "0"]), 2)

    def both_kinds(self, *options):
        """How many of each kind were seen running at the same time as the other."""
        self.release("deb", "snap")
        running, mixed, lock = [], [], threading.Lock()
        original = rt.run_cell

        def run_cell(config, engine, distro, artifact, *rest):
            with lock:
                running.append(artifact["format"])
                mixed.append(len(set(running)) == 2)
            try:
                return original(config, engine, distro, artifact, *rest)
            finally:
                with lock:
                    running.remove(artifact["format"])

        with mock.patch.object(rt, "run_cell", run_cell):
            _, report = self.run_command(everything_passes("snap", "ubuntu"), "0.5", *options, fmt="deb,snap", distro="ubuntu,ubuntu2404")
        return any(mixed), report

    def test_one_kind_after_the_other_when_both_do_not_fit(self):
        self.memory = 7500, 8000
        mixed, report = self.both_kinds()
        self.assertEqual((mixed, report["together"], len(report["cells"])), (False, False, 4))
        self.assertIn("one kind after the other", (self.root / "out" / "report.md").read_text())

    def test_both_kinds_together_when_they_fit(self):
        mixed, report = self.both_kinds()
        self.assertEqual((mixed, report["together"], len(report["cells"])), (True, True, 4))

    def test_a_machine_that_does_not_fit_is_refused_before_it_starts(self):
        self.release("snap")
        self.memory = 3000, 8000
        with (mock.patch.object(rt.platform, "machine", lambda: "x86_64"), mock.patch.object(rt, "memory", lambda: self.memory),
              mock.patch.dict(os.environ, {"PATH": f"{self.root}/bin:{os.environ['PATH']}", "FAKE_LOG": str(self.root / "calls"), "BUILD_TEST_ROOT": ""}),
              contextlib.redirect_stderr(io.StringIO()) as said):
            self.assertEqual(rt.main(["run", "--artifacts", str(self.root / "artifacts"), "--format", "snap", "--no-upgrade",
                                      "--output", str(self.root / "out")]), 2)
        self.assertIn("A virtual machine needs 5120 MiB", said.getvalue())
        self.assertEqual((self.calls("run "), list((self.root / "out").iterdir())), ([], []))
        code, _ = self.run_command(everything_passes("snap", "ubuntu"), "", "--vm-jobs", "1", fmt="snap", distro="ubuntu")
        self.assertEqual(code, 0)


class Preflight(unittest.TestCase):
    def run_command(self, *options, kvm="", memory=(7000, 7900), disk=14000, info=(0, "/\n", "")):
        answer = subprocess.CompletedProcess([], *info) if isinstance(info, tuple) else None
        engine = mock.Mock(**{"call.return_value": answer} if answer else {"call.side_effect": info})
        engine.name = "podman"
        self.asked = []

        def usage(path):
            self.asked.append(str(path))
            return mock.Mock(free=disk << 20)
        with (tempfile.TemporaryDirectory() as folder, mock.patch.object(rt, "kvm_problem", lambda: kvm),
              mock.patch.object(rt, "memory", lambda: memory), mock.patch.object(rt.os, "cpu_count", lambda: 2),
              mock.patch.object(rt.shutil, "disk_usage", usage),
              mock.patch.object(rt, "Engine", lambda _: engine),
              contextlib.redirect_stdout(io.StringIO()) as said):
            path = Path(folder) / "new" / "before.txt"
            code = rt.main(["preflight", "--output", str(path), *options])
            self.assertEqual(path.read_text(), said.getvalue())   # kept also when it fails
            return code, said.getvalue()

    def test_a_runner_as_github_describes_it(self):
        code, said = self.run_command("--format", "snap", "--distro", "ubuntu")
        self.assertEqual(code, 0, said)
        self.assertIn("snap on ubuntu", said)

    def test_each_thing_that_may_be_missing(self):
        for lacking, text in (({"kvm": "/dev/kvm: No such file"}, "/dev/kvm"), ({"memory": (4000, 7900)}, "MiB of memory"),
                              ({"disk": 3000}, "MiB of disk")):
            code, said = self.run_command("--format", "deb,snap", "--distro", "ubuntu2404", **lacking)
            self.assertEqual(code, 1)
            self.assertRegex(said, f"PROBLEM: .*{text}")

    def test_only_what_the_virtual_machines_need(self):
        for options in (("--format", "snap,deb", "--distro", "mint"), ("--distro", "ubuntu")):   # "all": maybe an old release
            self.assertEqual(self.run_command(*options, kvm="none", memory=(100, 7900), disk=1)[0], 0)

    def test_the_disk_is_the_one_of_the_engine(self):
        """Mounted apart, for instance: the space in / says nothing about it."""
        with tempfile.TemporaryDirectory() as folder:
            code, said = self.run_command("--format", "snap", "--distro", "ubuntu", info=(0, f"{folder}\n", ""))
            self.assertEqual((code, self.asked), (0, [folder]))
            self.assertIn(f"MiB free in {folder}", said)

    def test_a_disk_that_is_not_known_is_never_replaced_by_another(self):
        for info, text in (((125, "", "cannot open the storage"), "code 125: cannot open the storage"),
                           ((125, "/\n", ""), "code 125"), ((0, "\n", ""), "existing folder: ''"),
                           ((0, "/nonexistent/storage\n", ""), "existing folder: '/nonexistent"), ((0, "tmp\n", ""), "existing folder: 'tmp'"),
                           (subprocess.TimeoutExpired("podman", 120), "timed out")):
            code, said = self.run_command("--format", "snap", "--distro", "ubuntu", info=info)
            self.assertEqual((code, self.asked), (1, []), said)
            self.assertRegex(said, f"PROBLEM: Could not tell where podman keeps its files: .*{text}")
            self.assertIn("KVM: creates machines", said)   # the rest of the diagnosis is there
            code, said = self.run_command("--format", "deb", "--distro", "mint", info=info)   # no machine, no problem
            self.assertEqual(code, 0, said)
            self.assertIn("unknown", said)

    def test_device(self):
        self.assertIn("No such file", rt.kvm_problem("/nonexistent"))
        self.assertIn("does not create machines", rt.kvm_problem("/dev/null"))


class Storage(unittest.TestCase):
    def options(self, engine="podman", driver="overlay", volatile="true", **options):
        store = {"graphDriverName": driver, "graphStatus": {"Supports volatile": volatile}, "graphOptions": options}
        with (mock.patch.object(rt.shutil, "which", lambda name: name),
              mock.patch.object(rt.Engine, "call", lambda *_: mock.Mock(stdout=json.dumps(store)))):
            return rt.Engine(engine).storage

    def test_volatile_keeps_the_options_of_the_person(self):
        self.assertEqual(self.options(), ["--storage-opt=overlay.mountopt=volatile"])
        self.assertEqual(self.options(**{"overlay.mountopt": "nodev", "overlay.x": "y"}),
                         ["--storage-opt=overlay.mountopt=nodev,volatile", "--storage-opt=overlay.x=y"])

    def test_only_where_it_works(self):
        for what in ({"engine": "docker"}, {"driver": "vfs"}, {"volatile": "false"}, {"overlay.mount_program": {"Executable": "x"}}):
            with self.subTest(what):
                self.assertEqual(self.options(**what), [])


class Concurrency(unittest.TestCase):
    """containers, machines, processors, MiB available, MiB in total -> containers, machines, together"""

    def test_from_the_memory_and_the_processors(self):
        for what, given, expected in (
                ("a notebook with 16 GB", (31, 3, 24, 12500, 15600), (5, 1, True)),
                ("the same, with less of it free", (31, 3, 24, 11300, 15600), (4, 1, True)),
                ("the same, without machines", (31, 0, 24, 11300, 15600), (8, 0, True)),
                ("the same, only machines", (0, 3, 24, 12500, 15600), (0, 1, True)),
                ("the same, with fewer processors", (31, 0, 8, 11300, 15600), (4, 0, True)),
                ("the same, almost full", (31, 3, 24, 7500, 15600), (5, 1, False)),
                ("with 32 GB, limited by the processors", (31, 3, 24, 27000, 32000), (12, 2, True)),
                ("with 32 GB and more processors", (31, 0, 64, 27000, 32000), (16, 0, True)),
                ("with 64 GB and more processors", (40, 3, 64, 60000, 64000), (31, 3, True)),
                ("with 64 GB and few processors", (40, 6, 8, 60000, 64000), (4, 2, True)),
                ("with 64 GB and two processors", (40, 6, 2, 60000, 64000), (1, 1, True)),
                ("with 8 GB, both kinds", (31, 3, 4, 6500, 8000), (2, 1, False)),
                ("with 8 GB, only containers", (31, 0, 4, 6500, 8000), (2, 0, True)),
                ("with 8 GB, busy, only containers", (31, 0, 4, 3000, 8000), (1, 0, True)),
                ("with 4 GB, only containers", (31, 0, 2, 1500, 4000), (1, 0, True)),
                ("with 12 GB", (31, 3, 8, 10000, 12000), (2, 1, True)),
                ("fewer environments than room", (2, 1, 24, 60000, 64000), (2, 1, True)),
                ("nothing to run", (0, 0, 24, 60000, 64000), (0, 0, True))):
            with self.subTest(what):
                self.assertEqual(rt.concurrency(CONFIG, *given), expected)

    def test_the_automatic_choice_always_fits(self):
        machine, expected = CONFIG["vm"]["memory"] + 1024, CONFIG["limits"]["expected"]
        for total in (4000, 6000, 8000, 12000, 15600, 24000, 32000, 64000, 128000):
            for free in (0.2, 0.5, 0.7, 0.85, 0.95):
                for processors in (1, 2, 4, 8, 24, 64):
                    for containers, machines in ((31, 0), (0, 3), (31, 3), (1, 1)):
                        available = int(total * free)
                        given = (containers, machines, processors, available, total)
                        reserve = max(2048, total // 8)
                        with self.subTest(given):
                            try:
                                jobs, vm_jobs, together = rt.concurrency(CONFIG, *given)
                            except rt.UsageError:
                                self.assertTrue(machines and machine > min(available, total - reserve))
                                continue
                            self.assertEqual((bool(jobs), bool(vm_jobs)), (bool(containers), bool(machines)))
                            self.assertLessEqual(vm_jobs, max(1, processors // CONFIG["vm"]["cpus"]))
                            self.assertLessEqual(vm_jobs * machine, max(available, machine))
                            if jobs and vm_jobs and together:
                                self.assertLessEqual(jobs * expected + vm_jobs * machine, available - reserve)
                            if jobs > 1:
                                self.assertLessEqual(jobs * expected, available - reserve)

    def test_the_person_decides(self):
        small, big = (31, 3, 4, 3000, 8000), (31, 3, 24, 27000, 32000)
        for given, chosen, expected in (
                (small, (7, 3), (7, 3, True)),     # both: as they say, even if it does not fit
                (small, (None, 1), (1, 1, False)),
                (big, (3, None), (3, 2, True)),
                (big, (None, 3), (7, 3, True)),
                ((31, 0, 24, 27000, 32000), (2, 5), (2, 0, True))):
            with self.subTest(given=given, chosen=chosen):
                self.assertEqual(rt.concurrency(CONFIG, *given, *chosen), expected)
        with self.assertRaisesRegex(rt.UsageError, "--vm-jobs 1"):
            rt.concurrency(CONFIG, *small)

    def test_seen_at_the_same_time(self):
        for spans, expected in (([], 0), ([(0, 1)], 1), ([(0, 1), (1, 2)], 1), ([(0, 5), (1, 2), (1, 3), (4, 6)], 3)):
            self.assertEqual(rt.most_together(spans), expected)


class Keeping(unittest.TestCase):
    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.root = Path(folder.name)

    def test_cleaning_waits_for_every_project(self):
        first, second = rt.Cache(self.root, "a"), rt.Cache(self.root, "b")
        self.assertNotEqual(first.releases, second.releases)
        folder = os.open(self.root / "shared", os.O_RDONLY)
        self.addCleanup(os.close, folder)
        for cache in (first, second):
            with self.assertRaises(BlockingIOError):
                fcntl.flock(folder, fcntl.LOCK_EX | fcntl.LOCK_NB)
            cache.close()
        fcntl.flock(folder, fcntl.LOCK_EX | fcntl.LOCK_NB)

    def test_previous_release_is_downloaded_once_and_checked(self):
        content, asked = b"deb", []
        digest = f"sha256:{rt.hashlib.sha256(content).hexdigest()}"

        def gh(*args):
            asked.append(args[1])
            if args[1] == "view":
                return json.dumps({"tagName": "v1.0.0", "url": "", "assets": [{"name": "traco_1.0.0_amd64.deb", "digest": digest}]})
            (Path(args[args.index("--dir") + 1]) / "traco_1.0.0_amd64.deb").write_bytes(content)
            return ""

        kept = self.root / "kept"
        with mock.patch.object(rt, "gh", gh):
            for number, downloads in enumerate((1, 1, 2, 2)):
                if number == 2:
                    (kept / "v1.0.0" / "traco_1.0.0_amd64.deb").write_bytes(b"bad")
                dest = self.root / str(number)
                dest.mkdir()
                rt.download_release(CONFIG, "a/b", "v1.0.0", ["deb"], dest, kept)
                self.assertEqual((dest / "traco_1.0.0_amd64.deb").read_bytes(), content)
                self.assertEqual(asked.count("download"), downloads)
        self.assertEqual([p.name for p in (kept / "v1.0.0").iterdir()], ["traco_1.0.0_amd64.deb"])


class Published(unittest.TestCase):
    """Releases downloaded from GitHub, which are installed: by their version, new ones follow the whole
    contract, and the ones up to 0.1.3 have five formats and only their sums."""

    COMMIT = "c" * 40

    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.root = Path(folder.name)

    def publish(self, version):
        """The files of a complete release, as the workflow makes them."""
        rf = rt.release_files
        assets = self.root / f"v{version}"
        built = self.root / f"built-{version}"
        if not rf.has_all_formats(version):
            assets.mkdir()
            for fmt, name in rf.artifacts(version).items():
                if fmt != "snap":
                    (assets / name).write_text(f"{fmt} {version}")
            self.write_sums(assets, version)
            return assets
        for kind in rf.kinds_of(version):
            folder = built / f"packages-{kind}"
            folder.mkdir(parents=True)
            for name in rf.built_by(kind, version):
                (folder / name).write_text(INFO.get(name, f"{name} {version}"))
            rf.record(kind, folder, version, self.COMMIT)
        rf.collect(built, assets, version, self.COMMIT, rf.kinds_of(version))
        return assets

    def write_sums(self, assets, version):
        path = assets / rt.release_files.sums_name(version)
        path.unlink(missing_ok=True)
        path.write_text("".join(f"{rt.sha256(f)}  {f.name}\n" for f in sorted(assets.iterdir())))

    def gh(self, *args):
        if args[:2] == ("release", "list"):
            return json.dumps([{"tagName": p.name} for p in sorted(self.root.glob("v*"), reverse=True)])
        if args[0] == "api":
            return json.dumps({"sha": self.COMMIT})
        tag = args[2]
        files = sorted((self.root / tag).iterdir())
        if args[1] == "view":
            digests = {} if self.without_digests else {f.name: f"sha256:{rt.sha256(f)}" for f in files}
            return json.dumps({"tagName": tag, "url": tag, "assets": [{"name": f.name, "digest": digests.get(f.name)} for f in files]})
        wanted = [args[i + 1] for i, a in enumerate(args) if a == "--pattern"]
        for file in files:
            if file.name in wanted:
                shutil.copy(file, args[args.index("--dir") + 1])
        return ""

    def run_release(self, tag, *options, without_digests=True):
        """Exit code, the report and the environments that started: (format, previous one)."""
        self.without_digests, started = without_digests, []

        def run_cell(config, engine, distro, artifact, folder, previous, *_):
            started.append((artifact["format"], (previous or {}).get(artifact["format"])))
            checks = [rt.result(name, "pass") for name in rt.expected_checks(config, distro, artifact["format"])]
            return {"distro": distro, "distro_name": distro, "os": "", "image": "", "format": artifact["format"],
                    "artifact": artifact["name"], "sha256": artifact["sha256"], "arch": rt.ARCH, "log": "", "screenshots": [],
                    "seconds": 0, "span": [0, 1], "status": "pass", "checks": checks}
        out = self.root / "out"
        shutil.rmtree(out, ignore_errors=True)
        with (mock.patch.object(rt, "gh", self.gh), mock.patch.object(rt, "run_cell", run_cell), mock.patch.object(rt, "Engine"),
              mock.patch.object(rt.platform, "machine", lambda: "x86_64"), mock.patch.object(rt, "memory", lambda: (27000, 32000)),
              mock.patch.object(rt, "write_sample"), mock.patch.dict(os.environ, {"BUILD_TEST_ROOT": ""}),
              mock.patch.object(rt, "write_reports", lambda _, report, __: setattr(self, "report", report)),
              contextlib.redirect_stderr(io.StringIO()) as said):
            code = rt.main(["run", "--release", tag, "--distro", "ubuntu,fedora", "--output", str(out), *options])
        self.said = said.getvalue()
        return code, sorted({fmt for fmt, _ in started}), started

    ALL = ["appimage", "deb", "flatpak", "rpm", "snap", "tarball"]
    FIVE = [fmt for fmt in ALL if fmt != "snap"]

    def test_complete_releases(self):
        self.publish("0.1.3")
        self.assertEqual(self.run_release("v0.1.3")[:2], (0, self.FIVE))
        self.publish("0.2.0")
        code, formats, started = self.run_release("v0.2.0")
        self.assertEqual((code, formats), (0, self.ALL))
        self.assertTrue(all(previous for fmt, previous in started if fmt != "snap"))   # upgraded from 0.1.3
        self.assertIn("release-contract", [c["name"] for c in self.report["artifacts"][0]["checks"]])
        self.assertEqual(self.run_release("v0.2.0", "--format", "deb")[:2], (0, ["deb"]))

    def test_nothing_of_a_new_release_that_breaks_the_contract_is_installed(self):
        def without(name):
            return lambda assets: (assets / name).unlink()

        def without_any_trace_of_the_snap(assets):
            for name in ("traco-v0.2.0-x86_64.snap", "SNAP_BUILD_INFO"):
                (assets / name).unlink()
            info = json.loads((assets / "BUILD_INFO.json").read_text())
            del info["builds"]["snap"]
            (assets / "BUILD_INFO.json").write_text(json.dumps(info))
            self.write_sums(assets, "0.2.0")

        def changed(name, old, new, sums=True):
            def change(assets):
                text = (assets / name).read_text()
                self.assertIn(old, text)
                (assets / name).write_text(text.replace(old, new))
                if sums:
                    self.write_sums(assets, "0.2.0")
            return change
        for number, damage in enumerate((
                without("traco-v0.2.0-SHA256SUMS"), without("traco-v0.2.0-x86_64.snap"), without_any_trace_of_the_snap,
                without("SOURCE_COMMIT"), without("BUILD_INFO.json"), without("SNAP_BUILD_INFO"), without("FLATPAK_BUILD_INFO"),
                changed("traco_0.2.0_amd64.deb", "0.2.0", "other", sums=False), changed("traco_0.2.0_amd64.deb", "0.2.0", "other"),
                changed("SOURCE_COMMIT", "c", "d"), changed("BUILD_INFO.json", '"kind": "snap"', '"kind": "linux"'),
                changed("SNAP_BUILD_INFO", "architecture-variant amd64", "architecture-variant amd64v3"))):
            for digests in (True, False):   # those of GitHub agree with whatever is there
                with self.subTest(number, digests=digests):
                    shutil.rmtree(self.root / "v0.2.0", ignore_errors=True)
                    shutil.rmtree(self.root / "built-0.2.0", ignore_errors=True)
                    damage(self.publish("0.2.0"))
                    code, formats, _ = self.run_release("v0.2.0", "--no-upgrade", without_digests=digests)
                    self.assertEqual((code, formats), (1, []), self.said)

    def test_only_what_is_of_the_release_is_installed(self):
        """Another package, even with its own sums, is neither downloaded nor opened, and shows that the
        release is not the one that was approved."""
        assets = self.publish("0.2.0")
        extra = assets / "traco-v0.2.0-extra.snap"
        extra.write_text("extra")
        (assets / "extra-SHA256SUMS").write_text(f"{rt.sha256(extra)}  {extra.name}\n")
        for digests in (True, False):
            code, formats, _ = self.run_release("v0.2.0", "--no-upgrade", without_digests=digests)
            self.assertEqual((code, formats), (1, []))
            self.assertEqual(len(self.report["artifacts"]), 6)
            self.assertIn("unexpected: extra-SHA256SUMS, traco-v0.2.0-extra.snap", json.dumps(self.report["artifacts"]))
        self.publish("0.3.0")   # nor is it a release to upgrade from
        self.assertEqual(self.run_release("v0.3.0")[:2], (2, []))

    def test_what_was_not_downloaded_has_to_be_there(self):
        for name in ("traco-v0.2.0-x86_64.snap", "traco-v0.2.0-appimage-sources.tar"):
            shutil.rmtree(self.root / "v0.2.0", ignore_errors=True)
            shutil.rmtree(self.root / "built-0.2.0", ignore_errors=True)
            (self.publish("0.2.0") / name).unlink()
            self.assertEqual(self.run_release("v0.2.0", "--no-upgrade", "--format", "deb")[:2], (1, []))
            self.assertIn(f"missing: {name}", json.dumps(self.report["artifacts"]))

    def test_the_sources_are_not_downloaded(self):
        self.publish("0.2.0")
        asked = []
        real = self.gh
        with mock.patch.object(self, "gh", lambda *args: asked.extend(args) or real(*args)):
            self.assertEqual(self.run_release("v0.2.0", "--no-upgrade")[0], 0)
        self.assertIn("traco-v0.2.0-x86_64.snap", asked)
        self.assertFalse([a for a in asked if "sources.tar" in a])

    def test_the_answer_is_of_the_tag_that_was_asked(self):
        self.publish("0.1.3")
        self.publish("0.2.0")
        real = self.gh
        with mock.patch.object(self, "gh", lambda *args: real(*("v0.1.3" if a == "v0.2.0" else a for a in args))):
            self.assertEqual(self.run_release("v0.2.0", "--no-upgrade")[:2], (2, []))
        self.assertIn("Asked for v0.2.0", self.said)

    def test_the_commit_is_the_one_of_the_tag(self):
        self.publish("0.2.0")
        with mock.patch.object(Published, "COMMIT", "e" * 40):
            self.assertEqual(self.run_release("v0.2.0", "--no-upgrade")[:2], (1, []))
        self.assertIn("expected eeee", json.dumps(self.report["artifacts"]))

    def test_old_releases_also_need_a_reference(self):
        assets = self.publish("0.1.2")
        (assets / rt.release_files.sums_name("0.1.2")).unlink()
        self.assertEqual(self.run_release("v0.1.2", "--no-upgrade")[:2], (1, []))
        self.assertEqual(self.run_release("v0.1.2", "--no-upgrade", without_digests=False)[:2], (0, self.FIVE))

    def test_the_one_to_upgrade_from_follows_the_same_rules(self):
        self.publish("0.2.0")
        old = self.publish("0.1.3")
        for text in ("", None, "0" * 64 + "  traco_0.1.3_amd64.deb\n"):
            path = old / rt.release_files.sums_name("0.1.3")
            path.unlink(missing_ok=True)
            if text is not None:
                path.write_text(text)
            code, formats, _ = self.run_release("v0.2.0")
            self.assertEqual((code, formats), (2, []))
            self.assertIn("The files of v0.1.3 do not match their checksums", self.said)
        shutil.rmtree(old)
        self.publish("0.3.0")
        (self.root / "v0.2.0" / "BUILD_INFO.json").unlink()
        self.assertEqual(self.run_release("v0.3.0")[:2], (2, []))


JAVA_INFO = ("java-vendor Ubuntu\njava-version 21.0.1+2-1\njava-origin package openjdk-21-jre-headless 21.0.1+2-1 amd64 "
             f"source openjdk-21 21.0.1+2-1\njava-libjvm-original sha256:{'a' * 64}\n"
             f"java-libjvm-embedded sha256:{'b' * 64}\nrustc 1.0.0\nsystem image\n")
INFO = {"FLATPAK_BUILD_INFO": JAVA_INFO,
        "SNAP_BUILD_INFO": JAVA_INFO + "snapcraft 9.3.0 1\nopenjdk-21-jdk-headless:amd64\t21.0.1+2-1\n"
                                       "architecture-variant amd64\nprocessors-tested baseline Nehalem\n"}


if __name__ == "__main__":
    unittest.main()
