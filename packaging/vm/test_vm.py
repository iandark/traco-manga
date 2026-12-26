"""Tests of vm.sh, in its real container but with stand-ins for QEMU and SSH: no machine
starts. Needs Podman; the first run builds the image.

    python3 packaging/vm/test_vm.py
"""

import subprocess
import tempfile
import unittest
from pathlib import Path

HERE = Path(__file__).resolve().parent

# Runs the remote commands right there, with /machine in place of the machine's files.
# FAKE_* says what goes wrong.
FAKES = {
    "curl": "#!/bin/sh\necho \"$FAKE_SUM *ubuntu-26.04-server-cloudimg-amd64.img\"\n",
    "qemu-img": "#!/bin/sh\n",
    "cloud-localds": "#!/bin/sh\n",
    "qemu-system-x86_64": "#!/bin/sh\necho 'last words of the console' > /run/vm/console.log\n",
    "ssh": r"""#!/bin/bash
while [ "$1" != root@127.0.0.1 ]; do shift; done
shift
case "$*" in
    true) exit "${FAKE_BOOT:-0}" ;;
    "cloud-init status --wait"*) exit "${FAKE_CLOUD_INIT:-0}" ;;
    "cloud-init status --long"*) echo "detail: bad module" ;;
    "mkdir -p /out && uname -r") mkdir -p /machine && echo 6.0 ;;
    "tar -C / --no-same-owner"*) cat > /dev/null ;;
    systemd-run*) echo evidence > /machine/results; touch /ran; [ -z "${FAKE_HANG:-}" ] || exec sleep 60; exit "${FAKE_CODE:-0}" ;;
    "systemctl stop vm-command") echo stopped >> /machine/results ;;
    "tar -C /out -cf - .") [ -z "${FAKE_NO_OUT:-}" ] || { echo lost >&2; exit 255; }; tar -C /machine -cf - . ;;
    *) echo "unexpected: $*" >&2; exit 99 ;;
esac
""",
}


class Machine(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.image = subprocess.run([HERE / "build-image.sh"], check=True, capture_output=True, text=True).stdout.strip()

    def run_vm(self, **environment):
        """Exit code, output and what got to /out."""
        with tempfile.TemporaryDirectory() as folder:
            folder = Path(folder)
            mounts = []
            for name, text in FAKES.items():
                (folder / name).write_text(text)
                (folder / name).chmod(0o755)
                mounts += ["--volume", f"{folder / name}:/usr/local/bin/{name}:ro"]
            (folder / "out").mkdir()
            script = 'touch "/images/$FAKE_SUM.img"; bash /vm.sh the command; code=$?; [ ! -e /ran ] || echo RAN; exit $code'
            # /dev/kvm only has to look writable.
            done = subprocess.run(
                ["podman", "run", "--rm", "--entrypoint", "bash", "--security-opt", "label=disable", *mounts,
                 "--volume", f"{HERE / 'vm.sh'}:/vm.sh:ro", "--volume", f"{folder / 'out'}:/out", "--volume", "/dev/null:/dev/kvm",
                 "--tmpfs", "/images", "--env", "VM_RELEASE=26.04", "--env", "VM_COPY=/etc/hostname",
                 "--env", f"FAKE_SUM={'0' * 64}", *(a for k, v in environment.items() for a in ("--env", f"{k}={v}")),
                 self.image, "-c", script], capture_output=True, text=True, timeout=120)
            results = folder / "out" / "results"
            return done.returncode, done.stdout + done.stderr, results.read_text() if results.exists() else None

    def test_success(self):
        code, output, results = self.run_vm()
        self.assertEqual((code, results), (0, "evidence\n"), output)

    def test_cloud_init_failure_stops_before_the_command(self):
        for status in ("1", "2"):
            code, output, results = self.run_vm(FAKE_CLOUD_INIT=status)
            self.assertEqual((code, results), (125, None), output)
            self.assertNotIn("RAN", output)
            for text in ("detail: bad module", "last words of the console", f"cloud-init did not finish well (code {status})"):
                self.assertIn(text, output)

    def test_command_failure_keeps_its_code_and_the_evidence(self):
        code, _, results = self.run_vm(FAKE_CODE="7")
        self.assertEqual((code, results), (7, "evidence\n"))

    def test_command_that_never_ends(self):
        code, output, results = self.run_vm(FAKE_HANG="1", VM_TIMEOUT="2")
        self.assertEqual((code, results), (124, "evidence\nstopped\n"), output)
        self.assertIn("did not end in 2 s", output)

    def test_lost_results_are_never_a_success(self):
        for command, expected in (("0", 125), ("7", 7)):
            code, output, results = self.run_vm(FAKE_NO_OUT="1", FAKE_CODE=command)
            self.assertEqual((code, results), (expected, None), output)
            self.assertIn("could not copy /out", output)


if __name__ == "__main__":
    unittest.main()
