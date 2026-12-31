"""Tests of build-local.sh with a stand-in for Podman: nothing is built.

    python3 packaging/test_build_local.py
"""

import os
import shutil
import signal
import subprocess
import tempfile
import time
import unittest
from pathlib import Path

HERE = Path(__file__).resolve().parent

# "run" writes one file per kind and, with FAKE_WAIT, stays until $FAKE/go exists. Like the
# real one, it keeps what it inherits open until the end and does not stop with SIGINT or
# SIGTERM, only with "rm".
FAKE_PODMAN = """#!/bin/sh
echo "$*" >> "$FAKE/calls"
case "$1" in
    rm) while [ $# -gt 1 ]; do shift; done; kill -9 "$(cat "$1")" 2> /dev/null; exit 0 ;;
    run) ;;
    *) exit 1 ;;
esac
kind=snap
while [ $# -gt 0 ]; do
    case "$1" in
        --cidfile) echo $$ > "$2" ;;
        KIND=*) kind="${1#KIND=}" ;;
        *:/out) out="${1%:/out}" ;;
        *:/new) mkdir -p "${1%:/new}/downloads/$kind"; echo new > "${1%:/new}/downloads/$kind/file" ;;
    esac
    shift
done
trap '' INT TERM
echo "$kind $out" > "$FAKE/started.$$"
if [ -n "${FAKE_WAIT:-}" ] || [ "$kind" = "${FAKE_WAIT_FOR:-}" ]; then while [ -d "$FAKE" ] && [ ! -e "$FAKE/go" ]; do sleep 0.05; done; fi
[ "$kind" != "${FAKE_FAIL:-}" ] || exit 7
echo "$kind" > "$out/traco.$kind"
[ "$kind" != snap ] || echo image > "$out/vm-image"
"""


class BuildLocal(unittest.TestCase):
    def setUp(self):
        # A test started in the background ignores SIGINT, and so would the script.
        self.addCleanup(signal.signal, signal.SIGINT, signal.signal(signal.SIGINT, signal.default_int_handler))
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.root = Path(folder.name)
        self.repo, self.fake = self.root / "repo", self.root / "fake"
        for path in (self.repo / "linux", self.repo / "packaging/vm", self.repo / ".github/workflows", self.fake, self.root / "tmp"):
            path.mkdir(parents=True)
        shutil.copy(HERE / "build-local.sh", self.repo / "packaging")
        (self.repo / "linux/Cargo.toml").write_text('version = "1.2.3"\n')
        (self.repo / ".github/workflows/release.yml").write_text('  RUST_VERSION: "1.0.0"\n')
        image = self.repo / "packaging/vm/build-image.sh"
        image.write_text("#!/bin/sh\necho image\n")
        podman = self.fake / "podman"
        podman.write_text(FAKE_PODMAN)
        for script in (image, podman):
            script.chmod(0o755)
        for command in (["init", "-q"], ["add", "."], ["-c", "user.name=t", "-c", "user.email=t@example.org", "commit", "-qm", "t"]):
            subprocess.run(["git", "-C", self.repo, *command], check=True)
        self.out = self.root / "out"
        self.addCleanup((self.fake / "go").touch)   # whatever is still waiting ends

    def start(self, out, *kinds, **environment):
        # To a file, not a pipe: the fake may outlive the script and keep it open.
        errors = tempfile.TemporaryFile("w+", dir=self.root)
        self.addCleanup(errors.close)
        process = subprocess.Popen(
            [self.repo / "packaging/build-local.sh", out, *(kinds or ["linux", "flatpak"])],
            stdout=subprocess.DEVNULL, stderr=errors,
            env={**os.environ, "PATH": f"{self.fake}:{os.environ['PATH']}", "FAKE": str(self.fake),
                 "TMPDIR": str(self.root / "tmp"), "BUILD_TEST_ROOT": "", "BUILD_MEMORY": "8192", **environment})
        process.errors = errors
        return process

    def end(self, process):
        """Exit code and error output."""
        code = process.wait(20)
        process.errors.seek(0)
        return code, process.errors.read()

    def until(self, condition, what):
        limit = time.monotonic() + 20
        while not condition():
            self.assertLess(time.monotonic(), limit, what)
            time.sleep(0.02)

    def containers(self):
        return list(self.fake.glob("started.*"))

    def locked(self, folder=None):
        return subprocess.run(["flock", "--nonblock", folder or self.out, "true"]).returncode != 0

    def files(self, folder=None):
        return {p.name: p.read_text() for p in (folder or self.out).iterdir()}

    def test_builds_and_releases_the_folder(self):
        self.assertEqual(self.end(self.start(self.out))[0], 0)
        self.assertEqual(set(self.files()), {"traco.linux", "traco.flatpak", "traco-v1.2.3-SHA256SUMS", "SOURCE_COMMIT"})
        self.assertFalse(self.locked())
        self.assertEqual(list((self.root / "tmp").iterdir()), [])

    @unittest.skipUnless(os.access("/dev/kvm", os.W_OK), "build-local.sh asks for /dev/kvm")
    def test_snap(self):
        self.assertEqual(self.end(self.start(self.out, "snap"))[0], 0)
        self.assertEqual(self.files()["SNAP_BUILD_INFO"], "system image\n")
        self.assertNotIn("vm-image", self.files())

    def test_second_build_in_the_same_folder_is_refused(self):
        first = self.start(self.out, "linux", FAKE_WAIT="1")
        self.until(self.containers, "the first build to start")
        (self.root / "link").symlink_to(self.out)
        for name in (self.out, self.root / "link"):
            code, message = self.end(self.start(name))
            self.assertEqual((code, "in use" in message), (1, True), message)
        self.assertEqual((len(self.containers()), self.files()), (1, {}))
        (self.fake / "go").touch()
        self.assertEqual(self.end(first)[0], 0)
        self.assertEqual(len(self.files()), 3)

    def test_simultaneous_starts_have_one_winner(self):
        builds = [self.start(self.out, "linux", FAKE_WAIT="1") for _ in range(6)]
        self.until(lambda: sum(b.poll() is not None for b in builds) == 5, "five builds to be refused")
        (self.fake / "go").touch()
        self.assertEqual(sorted(self.end(b)[0] for b in builds), [0, 1, 1, 1, 1, 1])
        self.assertEqual(len(self.containers()), 1)

    def test_different_folders_are_independent(self):
        builds = [self.start(self.root / name, "linux", FAKE_WAIT="1") for name in ("a", "b")]
        self.until(lambda: len(self.containers()) == 2, "both builds to run at the same time")
        (self.fake / "go").touch()
        self.assertEqual([self.end(b)[0] for b in builds], [0, 0])
        for name in ("a", "b"):
            self.assertIn("SOURCE_COMMIT", self.files(self.root / name))

    def test_a_folder_with_files_is_left_as_it_is(self):
        self.end(self.start(self.out))
        before = self.files()
        code, message = self.end(self.start(self.out))
        self.assertEqual((code, "not empty" in message, self.files()), (1, True, before))

    def test_failure(self):
        self.assertEqual(self.end(self.start(self.out, FAKE_FAIL="flatpak"))[0], 7)
        self.assertLessEqual(set(self.files()), {"traco.linux"})   # without sums or SOURCE_COMMIT
        self.assertFalse(self.locked())

    def test_failure_stops_the_others(self):
        build = self.start(self.out, FAKE_FAIL="flatpak", FAKE_WAIT_FOR="linux")
        self.assertEqual(self.end(build)[0], 7)
        self.until(lambda: not self.locked(), "the other build to stop")
        self.assertEqual(self.files(), {})

    def test_the_memory_decides_how_many_run_at_the_same_time(self):
        for memory, together in (("8192", 2), ("8191", 1), ("0", 1)):
            with self.subTest(memory):
                build = self.start(self.root / memory, FAKE_WAIT="1", BUILD_MEMORY=memory)
                self.until(lambda: len(self.containers()) == together, "the builds to start")
                time.sleep(0.3)
                self.assertEqual(len(self.containers()), together)
                (self.fake / "go").touch()
                self.assertEqual(self.end(build)[0], 0)
                self.assertEqual(len(self.files(self.root / memory)), 4)
                for path in (*self.containers(), self.fake / "go"):
                    path.unlink()

    def test_a_machine_that_cannot_fit_is_refused_before_anything_starts(self):
        def meminfo(total, free):
            path = self.root / "meminfo"
            path.write_text(f"MemTotal: {total * 1024} kB\nMemFree: 1 kB\nMemAvailable: {free * 1024} kB\n")
            return {"MEMINFO": str(path), "BUILD_MEMORY": ""}

        for number, (total, free, kinds, code) in enumerate((
                (8000, 7900, ["linux", "snap"], 1), (16000, 9000, ["snap"], 1), (16000, 9300, ["snap"], 0),
                (4000, 1000, ["linux", "flatpak"], 0))):   # the containers alone always run, one by one
            if "snap" in kinds and not os.access("/dev/kvm", os.W_OK):
                continue
            with self.subTest(total=total, free=free, kinds=kinds):
                out = self.root / str(number)
                ended, message = self.end(self.start(out, *kinds, **meminfo(total, free)))
                self.assertEqual((ended, "needs 9216 MiB" in message, out.exists()), (code, code == 1, code == 0), message)
        if os.access("/dev/kvm", os.W_OK):
            chosen = {**meminfo(8000, 7900), "BUILD_MEMORY": "1"}
            self.assertEqual(self.end(self.start(self.out, "snap", **chosen))[0], 0)

    @unittest.skipUnless(os.access("/dev/kvm", os.W_OK), "build-local.sh asks for /dev/kvm")
    def test_the_memory_of_the_machine(self):
        """What the release workflow asks for, in a runner with 8 GB."""
        self.assertEqual(self.end(self.start(self.out, "snap", SNAP_MEMORY="5120", BUILD_MEMORY="6144"))[0], 0)
        calls = (self.fake / "calls").read_text()
        self.assertIn("--memory 6144m", calls)
        self.assertIn("VM_MEMORY=5120", calls)
        for value in ("0", "5g", "-1", "5120 1"):
            code, message = self.end(self.start(self.root / "other", "snap", SNAP_MEMORY=value))
            self.assertEqual((code, "SNAP_MEMORY must be" in message), (2, True), value)

    def test_cache(self):
        cache = self.root / "cache"
        build = self.start(self.out, BUILD_TEST_ROOT=str(cache), FAKE_WAIT="1")
        self.until(lambda: len(self.containers()) == 2, "the builds to start")
        self.assertTrue(self.locked(cache / "shared"))   # nobody cleans it now
        (self.fake / "go").touch()
        self.assertEqual(self.end(build)[0], 0)
        self.until(lambda: not self.locked(cache / "shared"), "the cache to be released")
        for kind in ("linux", "flatpak"):
            self.assertEqual((cache / "shared/downloads" / kind / "file").read_text(), "new\n")
        self.assertEqual(list((cache / "workspaces").iterdir()), [])
        self.assertIn(f"{cache}/shared:/cache:ro", (self.fake / "calls").read_text())

    def test_without_cache(self):
        cache = self.root / "cache"
        for number, options in enumerate(([], ["--no-cache"])):
            out = self.root / f"out{number}"
            build = self.start(*options, out, "linux", BUILD_TEST_ROOT=str(cache) if options else "")
            self.assertEqual(self.end(build)[0], 0)
            self.assertIn("SOURCE_COMMIT", self.files(out))
        self.assertFalse(cache.exists())
        self.assertNotIn("/cache", (self.fake / "calls").read_text())

    def test_interruption_stops_the_container_and_releases_the_folder(self):
        for number, code in ((signal.SIGINT, 130), (signal.SIGTERM, 143), (signal.SIGHUP, 129)):
            with self.subTest(number.name):
                build = self.start(self.out, FAKE_WAIT="1")
                self.until(lambda: len(self.containers()) == 2, "the builds to start")
                build.send_signal(number)
                self.assertEqual(self.end(build)[0], code)
                self.until(lambda: not self.locked(), "the folder to be released")
                self.assertEqual((self.files(), list((self.root / "tmp").iterdir())), ({}, []))
                for path in self.containers():
                    path.unlink()

    def test_killed_script_keeps_the_folder_while_its_container_runs(self):
        build = self.start(self.out, "linux", FAKE_WAIT="1")
        self.until(self.containers, "the build to start")
        build.kill()
        self.end(build)
        self.assertTrue(self.locked())
        self.assertIn("in use", self.end(self.start(self.out))[1])
        (self.fake / "go").touch()
        self.until(lambda: not self.locked(), "the folder to be released")
        self.assertIn("not empty", self.end(self.start(self.out))[1])   # incomplete: no sums, never reused


if __name__ == "__main__":
    unittest.main()
