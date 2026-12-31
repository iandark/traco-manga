"""Tests of distribution.py. That the workflows use it is in test_workflows.py.

    python3 packaging/test_distribution.py
"""

import contextlib
import io
import os
import shutil
import struct
import subprocess
import sys
import tarfile
import tempfile
import tomllib
import unittest
from pathlib import Path
from unittest import mock

import distribution
import release_files
import sources

TEXT = distribution.REGISTER.read_text()
ENTRIES = tomllib.loads(TEXT)["obligation"]


class Distribution(unittest.TestCase):
    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.folder = Path(folder.name)
        self.register = self.folder / "distribution.toml"

    def run_command(self, *args, text=TEXT, checks=None):
        if text is not None:
            self.register.write_text(text)
        with (mock.patch.object(distribution, "REGISTER", self.register), contextlib.redirect_stdout(io.StringIO()),
              mock.patch.object(distribution, "CHECKS", distribution.CHECKS if checks is None else checks),
              contextlib.redirect_stderr(io.StringIO()) as said):
            return distribution.main([str(a) for a in args]), said.getvalue()

    def blocked(self, wanted, *args, **options):
        code, said = self.run_command(*args, **options)
        self.assertEqual(code, 1, said)
        self.assertIn("PUBLICATION BLOCKED", said)
        self.assertIn(wanted, said)

    def test_everything_known_has_a_check_which_only_the_files_pass(self):
        self.assertEqual(set(distribution.CHECKS), distribution.KNOWN)
        self.assertEqual(self.run_command()[0], 0)
        code, said = self.run_command(self.folder)   # nothing in it
        self.assertEqual(code, 1)
        for entry in ENTRIES:
            self.assertIn(f"- {entry['id']} (", said)
            self.assertIn(entry["needed"], said)

    def test_without_a_check_it_is_pending_and_explained(self):
        for args in ((), (self.folder,)):
            for entry in ENTRIES:
                self.blocked(entry["missing"], *args, checks={})

    def test_missing_or_unreadable_register(self):
        self.blocked("Cannot read", text=None)
        self.blocked("Cannot read", text="not TOML")
        self.register.unlink()
        self.register.mkdir()
        self.blocked("Cannot read", text=None)

    def test_empty_register_or_declarations(self):
        for text in ("", "obligation = []", "approved = true", TEXT + "\n[approval]\nall = true\n"):
            self.blocked("distribution.toml", text=text)

    def test_deleting_an_obligation_does_not_settle_it(self):
        for index, entry in enumerate(ENTRIES):
            parts = TEXT.split("[[obligation]]")
            del parts[index + 1]
            self.blocked(f"missing: {entry['id']}", text="[[obligation]]".join(parts), checks=dict.fromkeys(distribution.KNOWN, print))

    def test_no_field_marks_one_as_settled(self):
        for field in ('status = "done"', "settled = true"):
            self.blocked("exactly", text=TEXT.replace('id = "java-source"', f'id = "java-source"\n{field}'))

    def test_invalid_entries(self):
        for old, new in (('formats = ["flatpak", "snap"]', "formats = []"), ('formats = ["flatpak", "snap"]', 'formats = "snap"'),
                         ('formats = ["flatpak", "snap"]', 'formats = ["msi"]'), ('id = "installed-notices"', 'id = "java-source"'),
                         ('basis = ["packaging/licenses/appimage-runtime.tsv"]', "basis = [26]"), ('basis = ["packaging/licenses/appimage-runtime.tsv"]', "")):
            self.assertIn(old, TEXT)
            self.blocked("distribution.toml", text=TEXT.replace(old, new, 1))

    def test_no_argument_or_variable_skips_it(self):
        for option in ("--force", "--skip", "--approved", "-f"):
            self.assertEqual(self.run_command(option)[0], 2)
        self.assertEqual(self.run_command(self.folder, "x")[0], 2)
        with mock.patch.dict(os.environ, {"FORCE": "1", "SKIP": "1", "DISTRIBUTION": "checked"}):
            self.assertEqual(self.run_command(self.folder)[0], 1)
        self.assertNotIn("environ", Path(distribution.__file__).read_text())

    def test_only_when_every_check_finds_its_files(self):
        """How it will be released: with files, not with a declaration."""
        def check_for(name):
            def check(folder):
                if not (folder / name).is_file():
                    raise release_files.Problem(f"{name} is not there")
            return check
        checks = {name: check_for(name) for name in distribution.KNOWN}
        files = self.folder / "dist"
        self.blocked("Not a folder", files, checks=checks)
        files.mkdir()
        self.assertEqual(self.run_command(checks=checks)[0], 0)   # the builds may start
        for name in sorted(distribution.KNOWN):
            self.blocked(f"{name} is not there", files, checks=checks)
            (files / name).touch()
        self.assertEqual(self.run_command(files, checks=checks)[0], 0)
        for name in distribution.KNOWN:   # one without a check is enough to refuse
            self.blocked(name, files, checks={k: v for k, v in checks.items() if k != name})

    def test_a_check_that_breaks_refuses(self):
        checks = {**dict.fromkeys(distribution.KNOWN, lambda _: None), "java-source": lambda _: 1 / 0}
        self.blocked("ZeroDivisionError", self.folder, checks=checks)

    def test_a_check_that_ends_the_program_refuses(self):
        """Even with code 0, and the ones after it are also looked at."""
        good = dict.fromkeys(distribution.KNOWN, lambda _: None)
        for code in (0, None, 1, "text"):
            checks = {**good, "java-source": lambda _, code=code: sys.exit(code), "installed-notices": lambda _: 1 / 0}
            self.blocked("SystemExit", self.folder, checks=checks)
            self.blocked("ZeroDivisionError", self.folder, checks=checks)

    def test_an_interruption_does_not_succeed(self):
        def interrupted(_):
            raise KeyboardInterrupt
        with self.assertRaises(KeyboardInterrupt):
            self.run_command(self.folder, checks={**dict.fromkeys(distribution.KNOWN, lambda _: None), "java-source": interrupted})

    def test_only_a_check_that_ends_without_an_answer_settles(self):
        """None is the only success; whoever writes `return False`, or `return True`, is refused."""
        good = dict.fromkeys(distribution.KNOWN, lambda _: None)
        self.assertEqual(self.run_command(self.folder, checks=good)[0], 0)
        for answer in (False, True, 0, 1, "", "error", [], release_files.Problem("returned, not raised")):
            self.blocked("instead of nothing", self.folder, checks={**good, "java-source": lambda _, a=answer: a})

    def test_what_is_not_a_function_never_settles(self):
        good = dict.fromkeys(distribution.KNOWN, lambda _: None)
        for value in (None, True, "done", 1):
            for args in ((), (self.folder,)):   # also before the builds
                self.blocked("not a function", *args, checks={**good, "java-source": value})

    def test_a_new_obligation_blocks_until_it_has_a_check(self):
        entry = TEXT.split("[[obligation]]")[1].replace("java-source", "new-one")
        self.blocked("- new-one (", text=f"{TEXT}\n[[obligation]]{entry}", checks=dict.fromkeys(distribution.KNOWN, print))


VERSION = distribution.version()
JAVA = "21.0.1+2-1~24.04.1"
CRATES = """Third-party
================================================================================
BSD (BSD-3-Clause)

  alloc-stdlib 0.2.4
  brotli-decompressor 5.0.3

Copyright (c) 2016 Dropbox, Inc.

================================================================================
Apache (Apache-2.0)

  libc 0.0.0

Copyright [yyyy] [name of copyright owner], or ask <owner@example.org>
"""


def tar_of(files, compression="gz"):
    output = io.BytesIO()
    with tarfile.open(fileobj=output, mode=f"w:{compression}") as tar:
        for name, data in files.items():
            entry = tarfile.TarInfo(name)
            entry.size = len(data)
            tar.addfile(entry, io.BytesIO(data))
    return output.getvalue()


def elf(digest=bytes(16)):
    """The smallest program with a section .digest_md5."""
    names = b"\0.digest_md5\0.shstrtab\0"
    header = b"\x7fELF\x02".ljust(40, b"\0") + struct.pack("<Q", 64 + 16 + len(names)) + bytes(10) + struct.pack("<HHH", 64, 3, 2)
    entries = [(0, 0, 0), (1, 64, 16), (13, 80, len(names))]
    return header + digest + names + b"".join(struct.pack("<IIQQQQ", n, 1, 0, 0, start, size).ljust(64, b"\0") for n, start, size in entries)


class Materials(unittest.TestCase):
    """Each check, with stand-ins for what is in the packages: accepted as it should be, and refused when
    anything is missing, changed or of another version. The packages themselves are only opened with the
    real ones, by whoever publishes: see docs/SNAP.md."""

    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.root = Path(folder.name)
        self.dist = self.root / "dist"
        self.dist.mkdir()
        locked = next(p for p in tomllib.loads((distribution.PACKAGING.parent / "linux/Cargo.lock").read_text())["package"] if p["name"] == "libc")
        crates = CRATES.replace("libc 0.0.0", f"libc {locked['version']}")
        self.packages = {}
        for fmt, name in release_files.artifacts(VERSION).items():
            (self.dist / name).write_text(fmt)
            self.packages[fmt] = self.root / fmt
            for own in distribution.OWN:
                self.put(distribution.notices(self.packages[fmt], fmt) / own.name, own.read_bytes())
            self.put(distribution.notices(self.packages[fmt], fmt) / "third-party.txt", crates.encode())
        self.bundles = {"linux": self.make_appimage(), "flatpak": self.make_java("flatpak"), "snap": self.make_java("snap")}
        for kind in self.bundles:
            self.write_bundle(kind)
        for target, name, value in (
                (distribution, "unpack", lambda fmt, package, scratch: self.packages[fmt]),
                (sources, "pinned", lambda project: self.pinned[project]), (sources, "pinned_runtime", lambda: ("1", sources.digest(elf()))),
                (sources, "runtime_parts", lambda: self.parts)):
            patch = mock.patch.object(target, name, value)
            patch.start()
            self.addCleanup(patch.stop)

    @staticmethod
    def put(path, data):
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_bytes(data)

    @staticmethod
    def source_package(name, version):
        """The files of a source package of Ubuntu."""
        folder, original = sources.folder_of(name, version), b"source of " + name.encode()
        dsc = (f"-----BEGIN PGP SIGNED MESSAGE-----\nFormat: 3.0 (quilt)\nSource: {name}\nVersion: {version}\nChecksums-Sha256:\n"
               f" {sources.digest(original)} {len(original)} {name}.orig.tar.xz\nFiles:\n x 1 y\n")
        return {f"{folder}/{name}.dsc": dsc.encode(), f"{folder}/{name}.orig.tar.xz": original}

    def make_java(self, kind):
        machine = b"JVM 21.0.1+2-1-24.04.1-Ubuntu"
        self.put(self.packages[kind] / "jre/lib/server/libjvm.so", machine)
        self.put(self.packages[kind] / "jre/legal/java.base/LICENSE", b"The GNU General Public License (GPL)")
        self.put(self.packages[kind] / "jre/legal/java.base/ASSEMBLY_EXCEPTION", b"Classpath Exception")
        info = (f"java-vendor Ubuntu\njava-version 21.0.1+2-1-24.04.1-Ubuntu\njava-origin package openjdk-21-jre-headless {JAVA} amd64 source openjdk-21 {JAVA}\n"
                f"java-libjvm-original sha256:{'0' * 64}\njava-libjvm-embedded sha256:{sources.digest(machine)}\nrustc 1.0\nsystem x\n")
        if kind == "snap":
            info += f"snapcraft 9.3 x\nopenjdk-21-jdk-headless {JAVA}\narchitecture-variant amd64\nprocessors-tested baseline\n"
        (self.dist / release_files.INFO_FILES[kind]).write_text(info)
        return {**self.source_package("openjdk-21", JAVA), "README.txt": b"x",
                "java-runtime.sh": (distribution.PACKAGING / "java-runtime.sh").read_bytes()}

    def make_appimage(self):
        root = self.packages["appimage"]
        patch = next(distribution.LICENSES.glob("gtk-*.patch"))
        self.gtk = patch.stem
        before = "".join(line[1:] for line in patch.read_text().splitlines(True) if line[0] in " -" and not line.startswith("--- "))
        gtk = tar_of({f"{self.gtk}/meson.build": before.encode(), f"{self.gtk}/COPYING": b"LGPL"}, "xz")
        self.pinned = {"gtk": (self.gtk.removeprefix("gtk-"), sources.digest(gtk)), "libadwaita": ("1.0", sources.digest(b"adwaita"))}
        self.libraries = {"libgtk-4.so.1": ("compiled", "-"), "libadwaita-1.so.0": ("compiled", "-"), "libtiff.so.6": ("compiled", "-"),
                          "libpango-1.0.so.0": ("pango1.0", "1.2+ds-1"), "libzstd.so.1": ("libzstd", "1.5")}
        for name in self.libraries:
            self.put(root / "usr/lib" / name, b"library " + name.encode())
        self.put(root / f"usr/share/doc/{self.gtk}/traco.patch", patch.read_bytes())
        self.put(root / f"usr/share/doc/{self.gtk}/copyright", b"LGPL")
        self.put(distribution.notices(root, "appimage") / "library-sources.txt",
                 f"{release_files.sources(VERSION)['linux']}\n{self.gtk} https://download.gnome.org/sources/, changed: x\n".encode())
        part = tar_of({"part-1/LICENSE": b"license of the part"})
        self.parts = [("type2-runtime", "1", "MIT", ["LICENSE"], sources.digest(part), "https://example.org/1.tar.gz")]
        runtime = {"type2-runtime-1.tar.gz": part}
        with mock.patch.object(sources, "runtime_parts", lambda: self.parts):
            self.put(root / "usr/share/doc/appimage-runtime/copyright", sources.runtime_notices(runtime.get).encode())
        (self.dist / release_files.artifacts(VERSION)["appimage"]).write_bytes(elf(b"m" * 16) + b"the file system")
        return {"README.txt": b"x", "build-appimage.sh": (distribution.PACKAGING / "build-appimage.sh").read_bytes(),
                f"compiled/{self.gtk}.tar.xz": gtk, f"compiled/{patch.name}": patch.read_bytes(), "compiled/libadwaita-1.0.tar.xz": b"adwaita",
                "runtime/type2-runtime-1.tar.gz": part, "libraries.tsv": self.listing(), **self.source_package("pango1.0", "1.2+ds-1")}

    def listing(self):
        folder = self.packages["appimage"] / "usr/lib"
        return "".join(f"{name}\t{sources.digest((folder / name).read_bytes())}\t{source}\t{version}\n"
                       for name, (source, version) in self.libraries.items()).encode()

    def write_bundle(self, kind):
        with contextlib.redirect_stdout(io.StringIO()), mock.patch.dict(os.environ, {"SOURCE_DATE_EPOCH": "1"}):
            sources.write(self.dist / release_files.sources(VERSION)[kind], self.bundles[kind])

    def pending(self):
        return {entry["id"]: reason for entry, reason in distribution.owed(ENTRIES, self.dist)}

    def refused(self, name, why):
        pending = self.pending()
        self.assertRegex(pending.get(name, "nothing"), why)
        return pending

    @contextlib.contextmanager
    def changed(self, path, data):
        """With other content or, with None, without the file; at the end, as it was."""
        kept = path.read_bytes()
        path.write_bytes(data) if data is not None else path.unlink()
        yield
        path.write_bytes(kept)

    @contextlib.contextmanager
    def bundle(self, kind, **changes):
        """The file of sources with other content; None takes a file out."""
        kept = self.bundles[kind]
        self.bundles[kind] = {name: data for name, data in {**kept, **changes}.items() if data is not None}
        self.write_bundle(kind)
        yield
        self.bundles[kind] = kept
        self.write_bundle(kind)

    def test_everything_is_there(self):
        self.assertEqual(self.pending(), {})

    def test_nothing_in_a_bundle_is_superfluous(self):
        """Without any of its files, or with another content, something refuses. The README only has to be there,
        and the text of a .dsc outside its fields is only checked when APT downloads it."""
        for kind, files in list(self.bundles.items()):
            for name in files:
                with self.subTest(name, kind=kind):
                    with self.bundle(kind, **{name: None}):
                        if name != "README.txt" or kind != "linux":
                            self.assertTrue(self.pending())
                    if name != "README.txt" and not name.endswith(".dsc"):
                        with self.bundle(kind, **{name: files[name] + b" "}):
                            self.assertTrue(self.pending())

    def test_without_a_bundle_or_with_the_one_of_another(self):
        paths = {kind: self.dist / name for kind, name in release_files.sources(VERSION).items()}
        for kind, wanted in (("linux", {"appimage-gtk-changes", "appimage-library-sources", "appimage-runtime"}),
                             ("flatpak", {"java-source"}), ("snap", {"java-source"})):
            for data in (None, b"not a file of sources", paths["snap" if kind == "linux" else "linux"].read_bytes()):
                with self.changed(paths[kind], data):
                    self.assertEqual(set(self.pending()), wanted)

    def test_the_java_of_the_package(self):
        for kind, name in release_files.INFO_FILES.items():
            with self.changed(self.packages[kind] / "jre/lib/server/libjvm.so", b"another 21.0.1+2-1-24.04.1-Ubuntu"):
                self.refused("java-source", "another libjvm.so")
            for file in ("LICENSE", "ASSEMBLY_EXCEPTION"):
                with self.changed(self.packages[kind] / "jre/legal/java.base" / file, None):
                    self.refused("java-source", "not in the package")
            text = (self.dist / name).read_text()
            for old, new, why in (("Ubuntu\njava-origin", "Ubuntu.2\njava-origin", "does not say that it is"), (JAVA, "21.0.1+2-2", "does not have the source of openjdk-21"),
                                  ("21.0.1+2", "21.0.2+2", "does not say that it is"), ("vendor Ubuntu", "vendor X", "invalid java-vendor")):
                self.assertIn(old, text)
                with self.changed(self.dist / name, text.replace(old, new).encode()):
                    self.refused("java-source", why)

    def test_a_source_package_of_another_version_or_not_whole(self):
        folder = sources.folder_of("openjdk-21", JAVA)
        dsc = self.bundles["snap"][f"{folder}/openjdk-21.dsc"]
        other = self.source_package("openjdk-21", "21.0.0+1-1")
        for changes, why in (({f"{folder}/openjdk-21.dsc": dsc.replace(b"Version: 21", b"Version: 22")}, "is not of openjdk-21"),
                             ({f"{folder}/openjdk-21.dsc": dsc.replace(b"Source: openjdk", b"Source: openjfx")}, "is not of openjdk-21"),
                             ({f"{folder}/openjdk-21.orig.tar.xz": None}, "are not the ones of its .dsc"),
                             ({f"{folder}/openjdk-21.orig.tar.xz": b"Source of openjdk-21"}, "does not match its .dsc"),
                             ({f"{folder}/extra": b"x"}, "are not the ones of its .dsc"),
                             ({name: None for name in self.bundles["snap"] if name.startswith("ubuntu/")} | other, "does not have the source of")):
            with self.bundle("snap", **changes):
                self.refused("java-source", why)

    def test_the_libraries_of_the_appimage(self):
        folder = self.packages["appimage"] / "usr/lib"
        with self.changed(folder / "libpango-1.0.so.0", b"another version"):
            self.refused("appimage-library-sources", "not of the libraries in the AppImage: libpango")
        for name in ("libextra.so.1", "gdk/libextra.so"):
            self.put(folder / name, b"x")
            self.refused("appimage-library-sources", "not of the libraries in the AppImage: .*libextra")
            (folder / name).unlink()
        with self.bundle("linux", **{"libraries.tsv": self.listing().replace(b"1.2+ds-1", b"1.3+ds-1")}):
            self.refused("appimage-library-sources", "does not have the source of pango1.0 1.3")
        self.libraries["libunknown.so.1"] = ("unknown", "1")
        self.put(folder / "libunknown.so.1", b"x")
        with self.bundle("linux", **{"libraries.tsv": self.listing()}):
            self.refused("appimage-library-sources", "without a review: libunknown")

    def test_the_change_to_gtk(self):
        doc = self.packages["appimage"] / "usr/share/doc"
        for path in (doc / self.gtk / "traco.patch", doc / self.gtk / "copyright", doc / "traco/library-sources.txt"):
            for data in (None, b"x"):
                with self.changed(path, data):
                    self.refused("appimage-gtk-changes", "copyright|license|patch|library-sources")
        self.pinned["gtk"] = (self.pinned["gtk"][0], "0" * 64)
        self.refused("appimage-gtk-changes", "is not the file that was used")
        other = tar_of({f"{self.gtk}/meson.build": b"another source", f"{self.gtk}/COPYING": b"LGPL"}, "xz")
        self.pinned["gtk"] = (self.pinned["gtk"][0], sources.digest(other))
        with self.bundle("linux", **{f"compiled/{self.gtk}.tar.xz": other}):
            self.refused("appimage-gtk-changes", "patch ended with code 1")

    def test_the_runtime(self):
        appimage = self.dist / release_files.artifacts(VERSION)["appimage"]
        with self.changed(appimage, appimage.read_bytes().replace(b".shstrtab", b".shstrtaB")):
            self.refused("appimage-runtime", "not the one of build-appimage.sh")
        with self.changed(appimage, b"not an AppImage"):
            self.refused("appimage-runtime", "is not an AppImage")
        with self.changed(self.packages["appimage"] / "usr/share/doc/appimage-runtime/copyright", b"https://example.org/license"):
            self.refused("appimage-runtime", "does not have the notices")
        self.parts[0] = ("type2-runtime", "2", *self.parts[0][2:])
        self.refused("appimage-runtime", "tsv is not of the runtime")

    def test_the_notices_of_every_format(self):
        for fmt, root in self.packages.items():
            for name in ("LICENSE", "NOTICE", "copyright", "third-party.txt"):
                for data in (None, b""):
                    with self.changed(distribution.notices(root, fmt) / name, data):
                        self.refused("installed-notices", f"{name} is not in the package")
            for name in ("LICENSE", "NOTICE", "copyright"):
                with self.changed(distribution.notices(root, fmt) / name, b"another"):
                    self.refused("installed-notices", f"{name} in the package is not")

    def test_the_authors_of_the_crates(self):
        for fmt, root in self.packages.items():
            path = distribution.notices(root, fmt) / "third-party.txt"
            text = path.read_text()
            for old, new, why in (("2016 Dropbox, Inc.", "<year> <owner>", "<year>' in place of a name"),
                                  ("2016 Dropbox, Inc.", "<year> <copyright holders>", "in place of a name"),
                                  ("2016 Dropbox, Inc.", "", "does not have the notice of alloc-stdlib"),
                                  ("  brotli-decompressor 5.0.3\n", "", "notice of brotli-decompressor"),
                                  ("alloc-stdlib 0.2.4", "alloc-stdlib 0.2.1", "not of this Cargo.lock"),
                                  ("Third-party", "Third party", "not the same in")):
                self.assertIn(old, text)
                with self.changed(path, text.replace(old, new).encode()):
                    self.refused("crate-attribution", why)

    def test_without_the_programs_that_open_the_packages(self):
        patch = mock.patch.object(distribution.shutil, "which", lambda name: None)
        with patch:
            self.refused("appimage-gtk-changes", "patch is not installed")
            with self.assertRaisesRegex(release_files.Problem, "bsdtar is not installed"):
                distribution.run("bsdtar")


@unittest.skipUnless(shutil.which("bsdtar"), "needs bsdtar")
class Tarball(unittest.TestCase):
    """What the installer of the tarball leaves, by running it."""

    def test_the_notices_are_installed(self):
        with tempfile.TemporaryDirectory() as folder:
            bundle, scratch = Path(folder) / "traco", Path(folder) / "scratch"
            for name in ("bin/traco", "share/applications/io.github.iandark.Traco.desktop", "share/metainfo/io.github.iandark.Traco.metainfo.xml",
                         "share/doc/traco/copyright", "share/doc/traco/third-party.txt"):
                Materials.put(bundle / name, name.encode())
            (bundle / "bin/traco").chmod(0o755)
            shutil.copy(distribution.PACKAGING.parent / "linux/install-release.sh", bundle)
            package = Path(folder) / "package.tar.gz"
            subprocess.run(["tar", "-C", folder, "-czf", package, "traco"], check=True)
            scratch.mkdir()
            root = distribution.unpack("tarball", package, scratch)
            for name in ("copyright", "third-party.txt"):
                self.assertEqual((distribution.notices(root, "tarball") / name).read_text(), f"share/doc/traco/{name}")
            shutil.rmtree(scratch)
            scratch.mkdir()
            (bundle / "install-release.sh").write_text("exit 0\n")
            subprocess.run(["tar", "-C", folder, "-czf", package, "traco"], check=True)
            with self.assertRaisesRegex(release_files.Problem, "is not the one of this source, install-release.sh"):
                distribution.unpack("tarball", package, scratch)


if __name__ == "__main__":
    unittest.main()
