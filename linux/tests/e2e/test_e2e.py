"""Tests of the end-to-end test's own tools: python3 -m unittest discover linux/tests/e2e"""

import os
import signal
import subprocess
import tempfile
import threading
import time
import unittest
import urllib.request
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
from unittest import mock

import proxy
import run
import ui


class DisplayNumber(unittest.TestCase):
    """What Xvfb may do with the descriptor it gets, played by a shell."""

    def ask(self, script, limit=5.0):
        ours, theirs = os.pipe()
        proc = subprocess.Popen(["sh", "-c", script.replace("FD", str(theirs))], pass_fds=(theirs,))
        os.close(theirs)
        try:
            return run.display_number(ours, limit)
        finally:
            os.close(ours)
            proc.kill()
            proc.wait()

    def test_says_the_display(self):
        self.assertEqual(self.ask("echo 97 >&FD"), 97)

    def test_said_in_pieces(self):
        self.assertEqual(self.ask("printf 9 >&FD; sleep 0.3; echo 7 >&FD; sleep 5"), 97)

    def test_ends_without_a_display(self):
        for script in ("exit 1", "printf 97 >&FD"):
            with self.subTest(script), self.assertRaisesRegex(RuntimeError, "ended.*xvfb.log"):
                self.ask(script)

    def test_says_something_else(self):
        for said in ("x", "", "-1"):
            with self.subTest(said), self.assertRaisesRegex(RuntimeError, "xvfb.log"):
                self.ask(f"echo '{said}' >&FD; sleep 5")

    def test_alive_and_silent(self):
        # Also after a partial answer, which a blocking read would wait to see finished,
        # and with an answer that never ends.
        for script in ("exec sleep 5", "printf 9 >&FD; exec sleep 5",
                       "while :; do printf 9 >&FD; sleep 0.05; done"):
            with self.subTest(script):
                start = time.monotonic()
                with self.assertRaisesRegex(RuntimeError, "in 0.5 s.*xvfb.log"):
                    self.ask(script, limit=0.5)
                self.assertLess(time.monotonic() - start, 2)


class StartDisplay(unittest.TestCase):
    def test_a_display_that_fails_leaves_nothing_behind(self):
        """No process, no descriptor."""
        class Args:
            bin = "target/release/traco"
            output = keep = None

        with tempfile.TemporaryDirectory() as folder:
            Args.output = folder
            env = run.Env(Args)
            fake = os.path.join(folder, "Xvfb")
            with open(fake, "w") as f:
                f.write("#!/bin/sh\nexec sleep 30\n")
            os.chmod(fake, 0o755)
            before = set(os.listdir("/proc/self/fd"))
            started = []
            popen = subprocess.Popen
            with mock.patch.dict(os.environ, PATH=f"{folder}:{os.environ['PATH']}"), \
                    mock.patch.object(run, "DISPLAY_START", 0.3), \
                    mock.patch.object(run.subprocess, "Popen",
                                      side_effect=lambda *a, **k: started.append(popen(*a, **k)) or started[-1]):
                with self.assertRaisesRegex(RuntimeError, "xvfb.log"):
                    env.start_display()
            self.assertEqual([p.poll() is None for p in started], [False])
            self.assertEqual(set(os.listdir("/proc/self/fd")), before)
            env.close()


class RecordedJava(unittest.TestCase):
    """The Java that the app is given, with a shell script as the real one."""

    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        real = Path(folder.name, "java")
        real.write_text("#!/bin/sh\necho real\n")
        real.chmod(0o755)

        class Args:
            bin = "target/release/traco"
            output = folder.name
            keep = None

        self.env = run.Env(Args)
        self.addCleanup(self.env.close)
        with mock.patch.dict(os.environ, PATH=f"{folder.name}:{os.environ['PATH']}"):
            self.env.record_java()

    def java(self, *args):
        proc = subprocess.Popen([self.env.java / "bin/java", *args], stdout=subprocess.PIPE, text=True)
        self.addCleanup(proc.stdout.close)
        self.addCleanup(proc.wait)
        self.addCleanup(proc.kill)
        return proc

    def test_a_run_that_ended_is_recorded(self):
        self.assertEqual(self.env.java_runs(), [])
        proc = self.java("-version")
        self.assertEqual(proc.communicate(timeout=10)[0], "real\n")
        self.assertEqual(self.env.java_runs(), [(proc.pid, f"{proc.pid} -version")])

    def test_without_a_record_it_does_not_say_there_was_no_run(self):
        (self.env.java / "runs").unlink()
        with self.assertRaises(FileNotFoundError):
            self.env.java_runs()

    def test_a_held_server_waits_to_be_released(self):
        with self.env.held_servers():
            self.assertEqual(self.java("-version").wait(10), 0)
            proc = self.java("-jar", "x")
            ui.wait(self.env.server_starts, 10, "the server's process")
            with self.assertRaises(subprocess.TimeoutExpired):
                proc.wait(0.5)
        self.assertEqual(proc.communicate(timeout=10)[0], "real\n")

    def test_a_held_server_ends_when_told_to(self):
        with self.env.held_servers():
            proc = self.java("-jar", "x")
            ui.wait(self.env.server_starts, 10, "the server's process")
            proc.terminate()
            self.assertEqual(proc.wait(10), -signal.SIGTERM)

    def test_a_server_held_for_too_long_fails(self):
        with mock.patch.object(run, "HOLD_LIMIT", 0), \
                mock.patch.object(run.shutil, "which", return_value="/bin/true"):
            self.env.record_java()
        with self.env.held_servers():
            self.assertEqual(self.java("-jar", "x").wait(10), 1)


class Requests(unittest.TestCase):
    def test_a_request_without_an_answer_yet_was_received(self):
        between = proxy.Proxy("http://127.0.0.1:1")  # nobody is asked
        self.addCleanup(between.close)
        answer = threading.Event()

        def forward(*_):
            self.assertTrue(answer.wait(10))
            return 200, "text/plain", b"page"

        with mock.patch.object(between, "_forward", forward), ThreadPoolExecutor(1) as pool:
            asking = pool.submit(lambda: urllib.request.urlopen(between.url + "/page", timeout=20).read())
            try:
                ui.wait(lambda: between.received, 5, "the request")
                self.assertEqual((between.received, between.answered), (["GET /page"], []))
            finally:
                answer.set()
            self.assertEqual(asking.result(20), b"page")
        self.assertEqual(between.answered, ["GET /page"])


if __name__ == "__main__":
    unittest.main()
