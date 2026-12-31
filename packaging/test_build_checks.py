"""Tests of the checks that the builds do on what they made: snap_cpu.py, appimage-libraries.sh and
java-info.sh, and of third-party-notices.sh, with stand-ins for the files, APT and downloads. The
builds themselves run the real thing.

    python3 packaging/test_build_checks.py
"""

import hashlib
import json
import os
import shutil
import struct
import subprocess
import tempfile
import unittest
from pathlib import Path
from unittest import mock

import snap_cpu

HERE = Path(__file__).resolve().parent


def elf(isa=None, machine=0x3e):
    """The smallest file with the note that says which processors it needs."""
    note = b"" if isa is None else struct.pack("<III4sIIII", 4, 16, 5, b"GNU\0", 0xc0008002, 4, isa, 0)
    head = b"\x7fELF\x02\x01\x01".ljust(16, b"\0") + struct.pack("<HHIQQQIHHHHHH", 3, machine, 1, 0, 64, 0, 0, 64, 56, 1 if note else 0, 0, 0, 0)
    return head + (struct.pack("<IIQQQQQQ", 0x6474e553, 4, 120, 0, 0, len(note), len(note), 8) + note if note else b"")


class Processors(unittest.TestCase):
    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.folder = Path(folder.name)
        for name in ("usr/bin/traco", "jre/bin/java", "jre/lib/server/libjvm.so", "jre/lib/libjsvml.so"):
            self.put(name, elf(1))

    def put(self, name, content):
        path = self.folder / name
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_bytes(content)

    def problems(self, **counts):
        with mock.patch.object(snap_cpu, "newer_instructions", lambda path: counts.get(path.name.split(".")[0], 0)):
            return snap_cpu.refused(snap_cpu.inspect(self.folder))

    def test_what_a_file_says_that_it_needs(self):
        for isa, names in ((None, []), (1, ["x86-64-baseline"]), (3, ["x86-64-baseline", "x86-64-v2"]), (4, ["x86-64-v3"])):
            self.assertEqual(snap_cpu.required_isa(elf(isa)), names)

    def test_a_file_that_needs_more_is_refused(self):
        self.assertEqual(self.problems(), [])
        for isa in (2, 4, 7, 8):
            self.put("jre/bin/java", elf(isa))
            self.assertRegex("".join(self.problems()), "^jre/bin/java says that it needs x86-64-v")

    def test_instructions_are_only_accepted_where_the_program_chooses(self):
        self.assertEqual(self.problems(traco=5, libjsvml=9), [])
        self.assertRegex("".join(self.problems(libjvm=1)), "^jre/lib/server/libjvm.so has 1 instructions")
        self.put("usr/bin/traco", elf(4))   # choosing does not excuse who says that it needs them
        self.assertEqual(len(self.problems(traco=5)), 1)

    def test_every_elf_counts_whatever_its_name(self):
        self.put("usr/share/data.bin", elf(4))
        self.put("usr/share/script", b"#!/bin/sh\n")
        (self.folder / "link").symlink_to("usr/share/data.bin")
        self.assertEqual(self.problems(), ["usr/share/data.bin says that it needs x86-64-v3"])

    def test_what_cannot_be_judged_is_an_error(self):
        self.put("usr/bin/other", elf(1, machine=0xb7))
        with self.assertRaisesRegex(snap_cpu.Problem, "not for x86-64"):
            self.problems()
        (self.folder / "usr/bin/other").unlink()
        (self.folder / "usr/bin/traco").unlink()
        with self.assertRaisesRegex(snap_cpu.Problem, "missing: usr/bin/traco"):
            self.problems()

    def test_instructions(self):
        def newer(*lines):
            text = "".join(f"  10:\t{line}\n" for line in lines)
            return len(snap_cpu.NEWER.findall(text)) - len(snap_cpu.OLDER.findall(text))
        for line in ("vmovdqu (%rax),%ymm0", "vpxor %xmm0,%xmm0,%xmm0", "shlx %rax,%rbx,%rcx", "mulx %rax,%rbx,%rcx", "popcnt %eax,%eax",
                     "pshufb %xmm1,%xmm0", "lzcnt %eax,%eax", "crc32b %al,%ecx", "kmovq %k1,%rax", "aesenc %xmm0,%xmm1", "vzeroupper"):
            self.assertEqual(newer(line), 1, line)
        for line in ("mov %rax,%rbx", "movdqu (%rax),%xmm0", "mulsd %xmm0,%xmm1", "verw 0x0(%rip)", "tzcnt %eax,%eax", "pextrw $0x1,%xmm0,%eax",
                     "syscall", "shl $1,%rax", "call 10 <vfprintf@plt>", "cmpxchg8b (%rdi)", "pand %xmm0,%xmm1"):
            self.assertEqual(newer(line), 0, line)


class Commands(unittest.TestCase):
    """The scripts, with stand-ins for the commands of the system."""

    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.root = Path(folder.name)
        (self.root / "bin").mkdir()

    def command(self, name, script):
        path = self.root / "bin" / name
        path.write_text(f"#!/bin/sh\n{script}\n")
        path.chmod(0o755)
        return path

    def run_script(self, name, *arguments, **environment):
        done = subprocess.run([HERE / name, *map(str, arguments)], capture_output=True, text=True,
                              env={"PATH": f"{self.root}/bin:{os.environ['PATH']}", "ROOT": str(self.root), **environment})
        return done.returncode, done.stdout, done.stderr


class AppImageLibraries(Commands):
    def setUp(self):
        super().setUp()
        (self.root / "os").write_text("VERSION_CODENAME=noble\n")
        self.suites = "noble noble-updates noble-security"
        self.versions, self.newest, self.identity = {"libzstd1:amd64": "1.5"}, {"libzstd1:amd64": "1.5"}, "aaaa"
        self.command("dpkg", 'shift; [ "$(printf "%s\\n" "$1" "$3" | sort -V | tail -n 1)" = "$1" ]')
        # The Build ID is the content of the file.
        self.command("readelf", 'echo "    Build ID: $(cat "$2")"')
        self.appimage = self.command("app", "mkdir -p squashfs-root/usr/lib; printf aaaa > squashfs-root/usr/lib/libzstd.so.1\n"
                                            "ln -s libzstd.so.1 squashfs-root/usr/lib/libzstd.so")

    def script(self, *arguments):
        (self.root / "libzstd.so.1").write_text(self.identity)
        self.command("dpkg-query", f'case "$1" in --search) echo "libzstd1:amd64: $ROOT/libzstd.so.1" ;; *) printf {self.versions["libzstd1:amd64"]} ;; esac')
        self.command("apt-cache", "shift; for p; do printf '%s:\\n  Installed: %s\\n  Candidate: %s\\n' \"$p\" "
                                  f"{self.versions['libzstd1:amd64']} {self.newest['libzstd1:amd64']}; done")
        self.command("apt-get", f'if [ "$1" = indextargets ]; then printf "%s\\n" {self.suites}; else echo "$*" >> "$ROOT/installed"; fi')
        return self.run_script("appimage-libraries.sh", *arguments, OS_RELEASE=str(self.root / "os"))

    def test_the_newest_versions_are_accepted(self):
        code, said, _ = self.script("check", self.appimage)
        self.assertEqual(code, 0)
        self.assertIn("libzstd.so.1 libzstd1:amd64 1.5\n", said)
        self.assertEqual(self.script("update")[0], 0)
        self.assertFalse((self.root / "installed").exists())

    def test_an_old_one_is_updated_and_refused(self):
        self.newest["libzstd1:amd64"] = "1.5-2ubuntu0.1"
        code, _, said = self.script("check", self.appimage)
        self.assertEqual(code, 1)
        self.assertIn("libzstd1:amd64 1.5, but Ubuntu has 1.5-2ubuntu0.1", said)
        self.assertEqual(self.script("update")[0], 0)
        self.assertEqual((self.root / "installed").read_text(), "install --yes --only-upgrade libzstd1:amd64\n")

    def test_a_file_that_is_not_the_one_of_the_package(self):
        """The same name and an installed package that is new: what counts is what went inside."""
        self.identity = "bbbb"
        code, _, said = self.script("check", self.appimage)
        self.assertEqual((code, "not from any installed package" in said), (1, True))

    def test_without_the_security_updates_nobody_knows(self):
        for self.suites in ("noble noble-updates", "noble noble-security", '""'):
            for arguments in (("update",), ("check", self.appimage)):
                code, _, said = self.script(*arguments)
                self.assertEqual((code, "APT has no list of noble-" in said), (1, True))

    def test_an_appimage_without_libraries_or_that_does_not_open(self):
        for script in ("mkdir -p squashfs-root/usr/lib", "exit 1"):
            self.assertEqual(self.script("check", self.command("app", script))[0], 1)


class Java(Commands):
    def setUp(self):
        super().setUp()
        self.home = self.root / "jdk"
        for folder in ("bin", "lib/server"):
            (self.home / folder).mkdir(parents=True)
        (self.home / "lib/server/libjvm.so").write_text("jvm")
        self.embedded = self.root / "jre"
        (self.embedded / "lib/server").mkdir(parents=True)
        (self.embedded / "lib/server/libjvm.so").write_text("jvm without symbols")
        self.command("dpkg-query", 'case "$1" in --search) echo "jre:amd64: x" ;; *) printf "package jre 21-1 amd64 source jdk 21-1" ;; esac')
        self.java("java.vendor = Vendor", "java.runtime.version = 21.0.1+2")

    def java(self, *properties):
        path = self.home / "bin/java"
        path.write_text("#!/bin/sh\ncat >&2 <<END\n" + "".join(f"    {p}\n" for p in properties) + "END\n")
        path.chmod(0o755)

    def test_of_a_package(self):
        code, said, _ = self.run_script("java-info.sh", self.home, self.embedded)
        self.assertEqual((code, said.splitlines()[:3]), (0, ["java-vendor Vendor", "java-version 21.0.1+2", "java-origin package jre 21-1 amd64 source jdk 21-1"]))
        self.assertEqual(said.splitlines()[3:], [f"java-libjvm-{name} sha256:{hashlib.sha256(text).hexdigest()}"
                                                 for name, text in (("original", b"jvm"), ("embedded", b"jvm without symbols"))])

    def test_without_a_known_source_or_the_file_it_describes_it_fails(self):
        self.assertNotEqual(self.run_script("java-info.sh", self.home, self.root)[0], 0)
        self.command("dpkg-query", "exit 1")
        code, said, _ = self.run_script("java-info.sh", self.home, self.embedded)
        self.assertNotEqual(code, 0)
        self.assertNotIn("java-origin", said)

    def test_without_the_version_it_fails(self):
        self.java("java.vendor = Vendor")
        self.assertNotEqual(self.run_script("java-info.sh", self.home, self.embedded)[0], 0)


class Notices(unittest.TestCase):
    def test_the_tool_stays_out_of_the_project(self):
        """cargo-about reads the licenses in the project's folder: its own, unpacked there, became one of
        Traçô in the Snap, which is built without Git, and its notices were not the ones of the others."""
        with tempfile.TemporaryDirectory() as folder:
            root, commands = Path(folder, "project"), Path(folder, "bin")
            (root / "packaging").mkdir(parents=True)
            commands.mkdir()
            shutil.copy(HERE / "third-party-notices.sh", root / "packaging")
            crates = []
            for name, file in (("hayro-font", "LICENSE_FOXIT"), ("hayro-cmap", "LICENSE.txt"), ("hayro-interpret", "CGATS_LICENSE.txt")):
                notice = Path(folder, name, "assets", file)
                notice.parent.mkdir(parents=True)
                notice.write_text(f"notice of {name}\n")
                crates.append({"name": name, "version": "1.0.0", "manifest_path": str(Path(folder, name, "Cargo.toml"))})
            Path(folder, "metadata.json").write_text(json.dumps({"packages": crates}))
            # The archive has a license, as the real one; the tool lists the ones that it sees in the project.
            scripts = {
                root / "packaging/download.sh": f"""dir="$(basename "$3" .tar.gz)"; mkdir -p "{folder}/$dir"
                    cp "{folder}/tool" "{folder}/$dir/cargo-about"; touch "{folder}/$dir/LICENSE-APACHE"
                    tar -czf "$3" -C "{folder}" "$dir" """,
                Path(folder, "tool"): f"""while [ "$1" != --output-file ]; do shift; done
                    find "{root}" -name 'LICENSE*' > "$2" """,
                commands / "cargo": f'cat "{folder}/metadata.json"',
            }
            for path, script in scripts.items():
                path.write_text(f"#!/bin/sh\nset -eu\n{script}\n")
                path.chmod(0o755)
            temporary = Path(folder, "tmp")
            temporary.mkdir()
            out = root / "linux/target/licenses/third-party.txt"
            subprocess.run([root / "packaging/third-party-notices.sh", out], check=True, capture_output=True,
                           env={**os.environ, "PATH": f"{commands}:{os.environ['PATH']}", "TMPDIR": str(temporary)})
            self.assertNotIn("LICENSE-APACHE", out.read_text())
            self.assertIn("notice of hayro-interpret", out.read_text())
            self.assertEqual(list(temporary.iterdir()), [])   # nothing is left behind


if __name__ == "__main__":
    unittest.main()
