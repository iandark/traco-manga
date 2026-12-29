"""Tests of the rules that the workflows must keep, read from their files: nothing runs in
GitHub. What only a runner can show is in docs/SNAP.md. Needs PyYAML.

    python3 packaging/test_workflows.py
"""

import json
import os
import re
import shutil
import subprocess
import tempfile
import tomllib
import unittest
from pathlib import Path

import yaml

import distribution
import release_files as rf

ROOT = Path(__file__).resolve().parents[1]
RELEASE = yaml.safe_load((ROOT / ".github/workflows/release.yml").read_text())
TESTS = yaml.safe_load((ROOT / ".github/workflows/release-tests.yml").read_text())
JOBS = RELEASE["jobs"]
BUILDS = {"linux-packages", "flatpak", "snap", "macos"}


def needs(job):
    found = job.get("needs", [])
    return [found] if isinstance(found, str) else found


def commands(job):
    return "\n".join(step.get("run", "") for step in job.get("steps", []))


def step(job, name):
    return next(i for i, s in enumerate(job["steps"]) if s.get("name") == name)


def simulate(event, ref_type, failed=(), distribution="checked"):
    """The jobs that GitHub would start. One without a status function in its `if` only runs when all
    it needs succeeded; one that was skipped counts as not succeeded."""
    succeeded, started = set(), set()
    waiting = dict(JOBS)
    while waiting:
        name = next(n for n in waiting if not set(needs(waiting[n])) & set(waiting))
        job = waiting.pop(name)
        condition = job.get("if", "true")
        assert not re.search(r"always|failure|cancelled|success", condition), f"{name}: extend this simulation"
        condition = condition.replace("&&", "and").replace("||", "or").replace("true", "True")
        condition = condition.replace("needs.prepare.outputs.distribution", repr(distribution))
        condition = condition.replace("github.event_name", repr(event)).replace("github.ref_type", repr(ref_type))
        if set(needs(job)) <= succeeded and eval(condition, {"__builtins__": {}}):
            started.add(name)
            if name not in failed:
                succeeded.add(name)
    return started


class Publication(unittest.TestCase):
    def test_a_tag_publishes_when_everything_passes(self):
        self.assertEqual(simulate("push", "tag"), set(JOBS))

    def test_a_manual_run_tests_but_never_publishes(self):
        for ref_type in ("branch", "tag"):
            started = simulate("workflow_dispatch", ref_type)
            self.assertEqual(set(JOBS) - started, {"publish", "post-release-tests"})

    def test_any_failure_prevents_it(self):
        for name in set(JOBS) - {"publish", "post-release-tests"}:
            self.assertNotIn("publish", simulate("push", "tag", failed={name}), name)

    def test_only_one_job_may_write(self):
        for workflow in (RELEASE, TESTS):
            self.assertEqual(workflow["permissions"], {"contents": "read"})
        for name, job in [*JOBS.items(), *TESTS["jobs"].items()]:
            expected = {"contents": "write"} if name == "publish" else {"contents": "read"}
            self.assertEqual(job.get("permissions", {"contents": "read"}), expected, name)

    def test_only_one_job_publishes(self):
        for name, job in [*JOBS.items(), *TESTS["jobs"].items()]:
            found = re.search(r"gh release (create|upload|edit|delete)|git (push|tag)|snapcraft (upload|push|login)", commands(job))
            self.assertEqual(bool(found), name == "publish", name)
        for path in (ROOT / ".github/workflows").iterdir():
            self.assertNotIn("secrets.", path.read_text())

    def test_checked_right_before(self):
        steps = [step.get("run", "") for step in JOBS["publish"]["steps"]]
        check = next(i for i, run in enumerate(steps) if "release_files.py verify dist --report" in run)
        self.assertEqual(steps[check + 1], "packaging/distribution.py dist")
        self.assertIn("gh release create", steps[check + 2])
        self.assertFalse([s for s in JOBS["publish"]["steps"] if "if" in s])
        self.assertNotRegex(commands(JOBS["publish"]), r"cargo|build-|sha256sum")
        self.assertLess(step(JOBS["publish"], "Install what opens the packages"), check)

    def test_the_included_java_is_the_one_whose_source_is_published(self):
        """Ubuntu's, in the Flatpak as in the Snap: see sources.py."""
        self.assertNotIn("setup-java", (ROOT / ".github/workflows/release.yml").read_text())
        build = JOBS["flatpak"]["steps"][step(JOBS["flatpak"], "Build Flatpak")]
        self.assertEqual(build["env"]["JAVA_HOME"], "/usr/lib/jvm/java-21-openjdk-amd64")
        self.assertIn("openjdk-21-jdk-headless", (ROOT / "packaging/install-build-deps.sh").read_text())


class Notes(unittest.TestCase):
    """What a release says is what CHANGELOG.md says of its version, and not a list of PRs and of who made them."""

    def notes(self, version, changelog):
        with tempfile.TemporaryDirectory() as folder:
            (Path(folder) / "packaging").mkdir()
            shutil.copy(ROOT / "packaging/release-notes.sh", Path(folder) / "packaging")
            (Path(folder) / "CHANGELOG.md").write_text(changelog)
            return subprocess.run(["sh", Path(folder) / "packaging/release-notes.sh", version, "a/b"], capture_output=True, text=True)

    def test_only_the_section_of_the_version(self):
        changelog = "# Changelog\n\n## [Unreleased]\n\n- Later\n\n## [1.10.0]\n\n- Ten\n\n## [1.1.0] - 2026-01-01\n\n### Added\n\n- `One`\n\n## [1.0.0]\n\n- Zero\n"
        done = self.notes("1.1.0", changelog)
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertEqual(done.stdout.split("## What's new\n")[1].strip(), "### Added\n\n- `One`")
        self.assertIn("traco-v1.1.0-macos-arm64.dmg", done.stdout)

    def test_a_version_without_notes(self):
        for changelog in ("## [1.0.0]\n\n- Zero\n", "## [1.1.0]\n\n## [1.0.0]\n\n- Zero\n"):
            done = self.notes("1.1.0", changelog)
            self.assertEqual((done.returncode, done.stdout), (1, ""))
            self.assertIn("no notes for 1.1.0", done.stderr)

    def test_the_workflow_uses_them(self):
        create = next(s["run"] for s in JOBS["publish"]["steps"] if "gh release create" in s.get("run", ""))
        self.assertIn("packaging/release-notes.sh", create)
        self.assertNotIn("--generate-notes", create)
        self.assertIn("packaging/release-notes.sh", next(s["run"] for s in JOBS["prepare"]["steps"] if s.get("id") == "version"))


class Obligations(unittest.TestCase):
    """What is owed to the licenses of third parties. The rules are in test_distribution.py."""

    EARLY = "Check the distribution obligations"

    def run_step(self, register=None):
        """The real step of `prepare`, in a copy of what it uses. Returns its code and its output."""
        with tempfile.TemporaryDirectory() as folder:
            packaging = Path(folder) / "packaging"
            (packaging / "licenses").mkdir(parents=True)
            for name in ("distribution.py", "release_files.py", "sources.py"):
                shutil.copy(ROOT / "packaging" / name, packaging)
            content = distribution.REGISTER.read_text() if register is None else register
            if content:
                (packaging / "licenses" / "distribution.toml").write_text(content)
            output = Path(folder) / "output"
            output.touch()
            script = JOBS["prepare"]["steps"][step(JOBS["prepare"], self.EARLY)]["run"]
            done = subprocess.run(["bash", "--noprofile", "--norc", "-eo", "pipefail", "-c", script], cwd=folder,
                                  env={"PATH": os.environ["PATH"], "GITHUB_OUTPUT": str(output)}, capture_output=True, text=True)
            return done.returncode, output.read_text(), done.stderr

    def test_a_tag_only_goes_on_with_a_check_for_everything(self):
        self.assertEqual(self.run_step()[:2], (0, "distribution=checked\n"))
        entry = distribution.REGISTER.read_text().split("[[obligation]]")[1].replace("java-source", "new-one")
        code, output, said = self.run_step(f"{distribution.REGISTER.read_text()}\n[[obligation]]{entry}")
        self.assertEqual((code, output), (1, ""))
        self.assertIn("- new-one (", said)
        self.assertIn("PUBLICATION BLOCKED", said)
        self.assertEqual(simulate("push", "tag", failed={"prepare"}, distribution=""), {"prepare"})

    def test_so_it_does_without_a_valid_register(self):
        for register in ("", "not TOML", "approved = true\n"):
            self.assertEqual(self.run_step(register)[:2], (1, ""), register)

    def test_a_check_that_did_not_run_does_not_publish(self):
        for value in ("", "true", "skipped"):
            self.assertEqual(set(JOBS) - simulate("push", "tag", distribution=value), {"publish", "post-release-tests"})

    def test_the_condition_comes_from_the_check_itself(self):
        prepare = JOBS["prepare"]
        self.assertEqual(prepare["outputs"]["distribution"], "${{ steps.distribution.outputs.distribution }}")
        early = prepare["steps"][step(prepare, self.EARLY)]
        self.assertEqual((early["id"], early["if"]), ("distribution", "github.event_name == 'push'"))
        self.assertEqual(early["run"].splitlines(), ["packaging/distribution.py", 'echo "distribution=checked" >> "$GITHUB_OUTPUT"'])
        self.assertEqual((ROOT / ".github/workflows/release.yml").read_text().count("distribution=checked"), 1)

    def test_by_hand_it_validates_and_never_publishes(self):
        """Even if somebody made the check pass: a run by hand has no input that reaches it."""
        for ref_type in ("branch", "tag"):
            for value in ("", "checked"):
                self.assertEqual(set(JOBS) - simulate("workflow_dispatch", ref_type, distribution=value), {"publish", "post-release-tests"})
        self.assertEqual(set(RELEASE[True]["workflow_dispatch"]["inputs"]), {"distros"})   # PyYAML reads "on" as True
        used = [name for name, job in JOBS.items() if "inputs." in json.dumps(job)]
        self.assertEqual(used, ["pre-release-tests"])

    def test_testing_a_release_does_not_depend_on_them(self):
        self.assertNotIn("distribution", (ROOT / ".github/workflows/release-tests.yml").read_text())
        for name in ("build-local.sh", "build-snap.sh", "release-test/release_test.py"):
            self.assertNotIn("distribution.py", (ROOT / "packaging" / name).read_text())


class Contract(unittest.TestCase):
    def test_builds_are_independent_and_all_required(self):
        for name in BUILDS:
            self.assertEqual(needs(JOBS[name]), ["prepare"])
        self.assertLessEqual(BUILDS, set(needs(JOBS["collect"])))

    def test_the_six_formats_go_by_name(self):
        for name in ("pre-release-tests", "post-release-tests"):
            self.assertEqual(set(JOBS[name]["with"]["formats"].split(",")), set(rf.artifacts("1.2.3")), name)
        matrix = tomllib.loads(rf.MATRIX.read_text())
        self.assertEqual(set(matrix["formats"]), set(rf.artifacts("1.2.3")))

    def test_what_is_asked_by_hand_only_adds_environments(self):
        self.assertTrue(JOBS["pre-release-tests"]["with"]["distros"].startswith("pre-release,"))

    def test_the_snap_is_built_in_the_conventional_machine(self):
        """And not in the runner, whose packages and compiler are of amd64v3."""
        job = JOBS["snap"]
        self.assertNotIn("build-snap.sh", commands(job))
        self.assertNotRegex(commands(job), "apt-get|snapcraft pack")
        self.assertIn("packaging/build-local.sh --no-cache dist snap", commands(job))
        order = [step(job, name) for name in ("Allow the use of KVM", "Check KVM, memory and disk", "Build Snap", "Record what was built")]
        self.assertEqual(order, sorted(order))
        limits = job["steps"][order[2]]["env"]
        self.assertEqual(int(limits["BUILD_MEMORY"]), int(limits["SNAP_MEMORY"]) + 1024)

    def test_the_app_for_macos_is_tested_before_it_is_published(self):
        job, tests = JOBS["macos"], JOBS["macos-tests"]
        self.assertLess(step(job, "Test"), step(job, "Create the disk image"))
        self.assertEqual(tests["strategy"]["matrix"]["runner"], ["macos-15", "macos-26", "xcode-27"])
        self.assertIn("check_release.py dist --run --server", tests["steps"][step(tests, "Check, install and open the app")]["run"])
        self.assertIn("macos-tests", needs(JOBS["publish"]))

    def test_how_long_the_files_are_kept(self):
        """The ones of each build, enough to go on with a run that failed; see docs/SNAP.md."""
        kept = {s["with"]["name"]: s["with"]["retention-days"] for job in JOBS.values() for s in job.get("steps", [])
                if "upload-artifact" in s.get("uses", "")}
        self.assertEqual(kept, {"packages-linux": 3, "packages-flatpak": 3, "packages-snap": 3, "packages-macos": 3, "diagnostics-snap": 14, "diagnostics-macos": 14, "release-files": 14})

    def test_the_tests_of_the_rules_run_before_the_builds(self):
        for path in (ROOT / "packaging").glob("test_*.py"):
            if path.name != "test_build_local.py":   # needs /dev/kvm and a tree of its own
                self.assertIn(f"packaging/{path.name}", commands(JOBS["prepare"]))

    def test_everybody_uses_the_joined_set(self):
        for job in (TESTS["jobs"]["test"], JOBS["macos-tests"], JOBS["publish"]):
            names = [s["with"].get("name", s["with"].get("pattern")) for s in job["steps"] if "download-artifact" in s.get("uses", "")]
            self.assertIn("release-files", names)
            self.assertFalse([n for n in names if n.startswith("packages-")])
        self.assertNotIn("merge-multiple", (ROOT / ".github/workflows/release.yml").read_text())

    def test_each_build_records_its_files(self):
        for name, kind in (("linux-packages", "linux"), ("flatpak", "flatpak"), ("snap", "snap"), ("macos", "macos")):
            self.assertIn(f"release_files.py record {kind} dist", commands(JOBS[name]))
            uploaded = [s["with"]["name"] for s in JOBS[name]["steps"] if "upload-artifact" in s.get("uses", "")]
            self.assertIn(f"packages-{kind}", uploaded)


class Tests(unittest.TestCase):
    STEPS = TESTS["jobs"]["test"]["steps"]

    def index(self, text):
        return next(i for i, step in enumerate(self.STEPS) if text in step.get("run", ""))

    def test_the_computer_and_the_sums_are_checked_first(self):
        first = self.index("release_test.py run")
        self.assertLess(self.index("release_test.py preflight"), first)
        self.assertLess(self.index("release_files.py verify built"), first)

    def test_evidence_is_kept_when_it_fails(self):
        upload = next(s for s in self.STEPS if "upload-artifact" in s.get("uses", ""))
        self.assertEqual(upload["if"], "always()")
        for folder in ("results", "diagnostics"):
            self.assertIn(folder, upload["with"]["path"].split())

    def test_nothing_hides_a_failure(self):
        for path in (ROOT / ".github/workflows").iterdir():
            self.assertNotRegex(path.read_text(), r"continue-on-error|\|\| true")
        for workflow in (RELEASE, TESTS):
            self.assertEqual(workflow["defaults"]["run"]["shell"], "bash")

    def test_every_job_has_a_limit(self):
        for name, job in [*JOBS.items(), *TESTS["jobs"].items()]:
            self.assertTrue("uses" in job or job["timeout-minutes"] <= 60, name)

    def test_actions_are_pinned(self):
        for path in (ROOT / ".github/workflows").iterdir():
            for used in re.findall(r"uses: (\S+)", path.read_text()):
                self.assertTrue(used.startswith("./") or re.search(r"@[0-9a-f]{40}$", used), used)


class AptSources(unittest.TestCase):
    LIST = "deb [arch=amd64 signed-by=/usr/share/keyrings/x.gpg] https://packages.microsoft.com/ubuntu/26.04/prod resolute main\n"
    STANZA = "Types: deb\nURIs: https://packages.microsoft.com/ubuntu/26.04/prod\nSuites: resolute\nComponents: main\n"
    OTHER = "deb http://archive.ubuntu.com/ubuntu resolute main\n"

    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.folder = Path(folder.name)
        (self.folder / "ubuntu.sources").write_text("URIs: mirror+file:/etc/apt/apt-mirrors.txt\n")

    def run_script(self, actions="true"):
        """The code, and the files with what is in them."""
        environment = {"PATH": os.environ["PATH"], "APT_SOURCES": str(self.folder), "GITHUB_ACTIONS": actions}
        done = subprocess.run([ROOT / "packaging/ci-apt-sources.sh"], env=environment, capture_output=True, text=True)
        self.said = done.stderr
        return done.returncode, self.files()

    def files(self):
        return {p.name: p.read_text(errors="replace") if os.access(p, os.R_OK) and p.is_file() else None for p in self.folder.iterdir()}

    def put(self, kind, text):
        for path in self.folder.glob("microsoft-prod.*"):
            path.unlink()
        (self.folder / f"microsoft-prod.{kind}").write_text(text)

    def left_out(self, kind, text):
        self.put(kind, text)
        before = self.files()
        before[f"microsoft-prod.{kind}.disabled"] = before.pop(f"microsoft-prod.{kind}")
        self.assertEqual(self.run_script(), (0, before), self.said)

    def kept(self, kind, text, why):
        self.put(kind, text)
        before = self.files()
        self.assertEqual(self.run_script(), (1, before), text)
        self.assertRegex(self.said, why)

    def test_only_the_unused_one(self):
        (self.folder / "other.list").write_text("deb https://example.org/ x main\n")
        self.left_out("list", self.LIST)
        self.assertEqual(self.run_script()[0], 0)   # already done, or an image that no longer has it

    def test_every_form_of_it(self):
        for text in (f"# a comment\n\n{self.LIST}", self.LIST + self.LIST.replace("deb ", "deb-src "), self.LIST + "# " + self.OTHER,
                     "deb https://packages.microsoft.com/ubuntu/26.04/prod resolute main # why\n", self.LIST.rstrip("\n")):
            self.left_out("list", text)
        for text in (self.STANZA, f"# a comment\n{self.STANZA}\n\n{self.STANZA}", self.STANZA.replace("URIs:", "uris:"),
                     self.STANZA + "Signed-By:\n -----BEGIN PGP PUBLIC KEY BLOCK-----\n .\n mQINB: x\n -----END PGP PUBLIC KEY BLOCK-----\n",
                     self.STANZA.replace("URIs: ", "URIs:\n "), self.STANZA.replace("prod\n", "prod https://packages.microsoft.com/x\n")):
            self.left_out("sources", text)

    def test_never_outside_a_runner(self):
        self.put("list", self.LIST)
        self.assertEqual(self.run_script(actions=""), (1, self.files()))
        self.assertIn("microsoft-prod.list", self.files())

    def test_mixed_files_stay(self):
        for text in (self.LIST + self.OTHER, self.OTHER + self.LIST, self.OTHER, self.LIST + "deb [trusted=yes] https://example.org/ x main\n",
                     self.LIST.replace("https://packages.microsoft.com/", "https://packages.microsoft.com.example.org/"),
                     self.LIST.replace("https:", "http:")):
            self.kept("list", text, "more than Microsoft's repository: http")
        ubuntu = self.STANZA.replace("https://packages.microsoft.com/", "http://archive.ubuntu.com/")
        for text in (self.STANZA + "\n" + ubuntu, ubuntu + "\n" + self.STANZA, self.STANZA.replace("prod\n", "prod http://archive.ubuntu.com/x\n"),
                     self.STANZA.replace("prod\n", "prod\n http://archive.ubuntu.com/x\n"), self.STANZA + "# x\nURIs: file:/x\n"):
            self.kept("sources", text, "more than Microsoft's repository: (http|file)")

    def test_what_is_not_understood_stays(self):
        for text in (self.LIST + "something\n", self.LIST + "deb\n", self.LIST + "deb [arch=amd64 https://packages.microsoft.com/x y main\n"):
            self.kept("list", text, "more than Microsoft's repository: line 2|repository: \\[arch")
        self.kept("sources", self.STANZA + "something\n", "line 5")
        self.kept("sources", self.STANZA + "\nTypes: deb\nSuites: x\n", "a stanza without URIs")
        for kind in ("list", "sources"):
            self.kept(kind, "", "no repository")
            self.kept(kind, "# nothing\n", "no repository")

    def test_something_already_left_out_is_not_replaced(self):
        for make in (lambda p: p.write_text("old"), lambda p: p.symlink_to("/nonexistent")):
            self.put("list", self.LIST)
            make(self.folder / "microsoft-prod.list.disabled")
            before = self.files()
            self.assertEqual(self.run_script(), (1, before))
            self.assertIn("already there", self.said)

    def test_not_a_regular_file(self):
        (self.folder / "elsewhere").write_text(self.LIST)
        (self.folder / "microsoft-prod.list").symlink_to(self.folder / "elsewhere")
        self.assertEqual(self.run_script(), (1, self.files()))
        self.assertIn("not a regular file", self.said)

    @unittest.skipIf(os.geteuid() == 0, "root reads everything")
    def test_unreadable(self):
        self.put("list", self.LIST)
        (self.folder / "microsoft-prod.list").chmod(0)
        self.assertEqual(self.run_script(), (1, self.files()))
        self.assertIn("could not be read", self.said)


if __name__ == "__main__":
    unittest.main()
