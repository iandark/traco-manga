#!/usr/bin/env python3
"""Writes the files that the Windows tests open. usage: make_corpus.py DIRECTORY

They are the ones of the macOS and Linux tests, whose scripts are used here; only what they make with tools
that Windows does not have is made in another way.
"""
import os
import shutil
import struct
import subprocess
import sys
import tarfile
import tempfile
import types
import zipfile
import zlib
from io import BytesIO
from pathlib import Path

# Only used by the Linux release tests to look at /dev/kvm.
sys.modules.setdefault("fcntl", types.ModuleType("fcntl"))
sys.path.insert(0, str(Path(__file__).resolve().parents[2] / "macos/TracoTests"))
import make_corpus as macos  # noqa: E402

png = macos.png


def zipped(path, entries, compression=zipfile.ZIP_DEFLATED):
    with zipfile.ZipFile(path, "w", compression) as file:
        for name, data in entries:
            file.writestr(name, data)


def archives(out):
    zipped(out / "order.cbz", macos.ENTRIES)
    shutil.copy(out / "order.cbz", out / "really-a-zip.cbr")
    (out / "truncated.cbz").write_bytes((out / "order.cbz").read_bytes()[:300])
    (out / "empty.cbz").write_bytes(b"PK\x05\x06" + bytes(18))
    zipped(out / "no-images.cbz", [("notes.txt", b"not an image")])
    with tarfile.open(out / "order.cbt", "w") as file:
        for name, data in macos.ENTRIES:
            entry = tarfile.TarInfo(name)
            entry.size = len(data)
            file.addfile(entry, BytesIO(data))
    # A page that claims 100000 x 100000 pixels, between two good ones.
    bomb = bytearray(png("ffffff"))
    bomb[16:24] = struct.pack(">II", 100_000, 100_000)
    bomb[29:33] = struct.pack(">I", zlib.crc32(bomb[12:29]))
    zipped(out / "bad-page.cbz", [("1.png", png("ff0000")), ("2.png", bytes(bomb)), ("3.png", png("00ff00"))])
    # 300 MB of zeros in one image, over the limit of 256.
    with zipfile.ZipFile(out / "bomb.cbz", "w", zipfile.ZIP_DEFLATED, compresslevel=1) as file:
        with file.open("1.png", "w") as entry:
            for _ in range(300):
                entry.write(bytes(1 << 20))
    # Marked as encrypted, in both headers: no page may come out of it.
    data = bytearray((out / "order.cbz").read_bytes())
    for signature, flags in ((b"PK\x03\x04", 6), (b"PK\x01\x02", 8)):
        at = data.find(signature)
        while at >= 0:
            data[at + flags] |= 1
            at = data.find(signature, at + 4)
    (out / "password.cbz").write_bytes(data)
    # The tar of Windows is bsdtar, which makes 7z.
    with tempfile.TemporaryDirectory() as folder:
        for name, content in macos.ENTRIES[:-1]:
            path = Path(folder, name)
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_bytes(content)
        tar = Path(os.environ["SystemRoot"], "System32/tar.exe")
        subprocess.run([tar, "--format", "7zip", "-cf", out / "order.cb7", "-C", folder, "."], check=True)


def main():
    out = Path(sys.argv[1])
    out.mkdir(parents=True, exist_ok=True)
    macos.linux.write_sample(out / "sample.cbz")   # also sample.cbr, sample.pdf and damaged.pdf
    for name, data in macos.pdfs():
        (out / f"{name}.pdf").write_bytes(data)
    archives(out)


if __name__ == "__main__":
    main()
