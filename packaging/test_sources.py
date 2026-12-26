"""Tests of how sources.py collects the source code, with stand-ins for APT and the network. What it
makes is checked by distribution.py, whose tests are in test_distribution.py.

    python3 packaging/test_sources.py
"""

import contextlib
import io
import os
import tempfile
import unittest
from pathlib import Path
from unittest import mock

import sources

ORIGINAL = b"original"
DSC = f"Source: x\nVersion: 1:2.0-1\nChecksums-Sha256:\n {sources.digest(ORIGINAL)} {len(ORIGINAL)} x_2.0.orig.tar.xz\n".encode()
STANZA = """Package: {name}
Version: {version}
Checksums-Sha256:
 {dsc} {dsc_size} x_2.0-1.dsc
 {original} {size} x_2.0.orig.tar.xz
Directory: pool/x
"""


class Collect(unittest.TestCase):
    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.root = Path(folder.name)
        self.lists = self.root / "sources.list.d"
        self.lists.mkdir()
        (self.lists / "ubuntu.sources").write_text("Types: deb\nURIs: mirror+file:/etc/apt/apt-mirrors.txt\nSuites: noble noble-security\n")
        self.values = {"dsc": sources.digest(DSC), "dsc_size": len(DSC), "original": sources.digest(ORIGINAL), "size": len(ORIGINAL)}
        self.stanzas = [STANZA.format(name="x", version=v, **self.values) for v in ("1:1.0-1", "1:2.0-1")]
        self.uris = "'http://a/x_2.0-1.dsc' x_2.0-1.dsc 1 SHA512:x\n'http://a/x_2.0.orig.tar.xz' x_2.0.orig.tar.xz 1 SHA512:x\n"
        self.network = {"http://a/x_2.0-1.dsc": DSC, "http://a/x_2.0.orig.tar.xz": ORIGINAL}
        for patch in (mock.patch.object(sources, "run", self.run_command), mock.patch.dict(os.environ, {"APT_SOURCES": str(self.lists), "SOURCE_DATE_EPOCH": "1"}),
                      contextlib.redirect_stdout(io.StringIO())):
            patch.__enter__()
            self.addCleanup(patch.__exit__, None, None, None)

    def run_command(self, *command, **_):
        if command[0] == "apt-cache":
            return "\n".join(self.stanzas)
        if command[0] == "apt-get":
            return self.uris if "source" in command else ""
        _, url, checksum, path = command   # download.sh, which compares the sum
        if sources.digest(self.network[url]) != checksum:
            raise sources.Problem("download.sh ended with code 1")
        path.write_bytes(self.network[url])
        return ""

    def fetch(self, version="1:2.0-1"):
        with tempfile.TemporaryDirectory(dir=self.root) as folder:
            sources.Ubuntu(Path(folder) / "apt").fetch("x", version, Path(folder) / "out")
            return sources.files(Path(folder) / "out")

    def test_the_exact_version(self):
        self.assertEqual(self.fetch(), {"x_2.0-1.dsc": DSC, "x_2.0.orig.tar.xz": ORIGINAL})
        with self.assertRaisesRegex(sources.Problem, "does not have the source of x 1:3.0-1"):
            self.fetch("1:3.0-1")

    def test_what_does_not_match_stops_it(self):
        self.network["http://a/x_2.0.orig.tar.xz"] = b"changed"
        self.assertRaises(sources.Problem, self.fetch)
        self.uris = self.uris.splitlines()[0] + "\n"
        with self.assertRaisesRegex(sources.Problem, "not the ones of the index: x_2.0.orig.tar.xz"):
            self.fetch()

    def test_the_lists_of_the_system_with_the_sources(self):
        sources.Ubuntu(self.root / "apt")
        self.assertEqual((self.root / "apt/ubuntu.sources").read_text(),
                         "Types: deb-src\nURIs: http://archive.ubuntu.com/ubuntu/\nSuites: noble noble-security\n")
        self.assertIn("mirror+file", (self.lists / "ubuntu.sources").read_text())

    def test_java(self):
        info = self.root / "INFO"
        info.write_text("java-origin package jre 1:2.0-1 amd64 source x 1:2.0-1\n")
        output = self.root / "traco-v1.2.3-snap-sources.tar"
        made = []
        for _ in range(2):
            sources.collect_java(info, output)
            made.append(output.read_bytes())
        self.assertEqual(*made)   # always the same file
        bundle = sources.Bundle(output)
        bundle.require_package("x", "1:2.0-1")
        self.assertIn("ubuntu/x_1%3a2.0-1/x_2.0-1.dsc", bundle.content)
        self.assertIn("traco-v1.2.3-x86_64.snap", bundle.content["README.txt"].decode())
        info.write_text("java-origin repository https://example.org/jdk abc build https://example.org/x def\n")
        with self.assertRaisesRegex(sources.Problem, "source is not known"):
            sources.collect_java(info, output)

    def test_a_name_that_says_nothing(self):
        with self.assertRaisesRegex(sources.Problem, "Not the name"):
            sources.package_of(self.root / "sources.tar")

    def test_what_the_repository_says_agrees(self):
        """The scripts, the lists of parts and libraries, and the change to GTK are of the same versions."""
        self.assertTrue((sources.LICENSES / f"gtk-{sources.pinned('gtk')[0]}.patch").is_file())
        self.assertEqual(sources.needs_source() & set(sources.COMPILED), set(sources.COMPILED))
        parts = sources.runtime_parts()
        self.assertEqual(parts[0][:2], ("type2-runtime", sources.pinned_runtime()[0]))
        self.assertEqual({p[0] for p in parts}, {"type2-runtime", "fuse", "squashfuse", "musl", "zstd", "zlib", "mimalloc"})
        for row in sources.table(sources.LICENSES / "appimage-libraries.tsv"):
            self.assertIn(len(row), (3, 4))
            if row[1] == "allowed" and row[2].startswith("LGPL"):
                self.assertEqual(row[3:], ["source"], row[0])


if __name__ == "__main__":
    unittest.main()
