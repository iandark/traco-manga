"""Tests of the end-to-end test's own tools: python3 -m unittest discover tests/e2e"""

import os
import subprocess
import time
import unittest

import run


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

        import tempfile
        from unittest import mock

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


if __name__ == "__main__":
    unittest.main()
