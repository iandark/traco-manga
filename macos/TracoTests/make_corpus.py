#!/usr/bin/env python3
"""Writes the files that the macOS tests open. usage: make_corpus.py DIRECTORY

They are the ones of the Linux release tests (packaging/release-test, which has the images), and
others that lie about their size, take too long or have names that must not become paths.
"""
import io
import shutil
import struct
import subprocess
import sys
import tarfile
import tempfile
import zipfile
import zlib
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / "packaging/release-test"))
import release_test as linux  # noqa: E402

BOMB_SIDE = 26755
COVER = b"q 600 0 0 900 0 0 cm /Im0 Do Q"


def write(objects):
    out, offsets = bytearray(b"%PDF-1.5\n"), []
    for number, body in enumerate(objects, 1):
        offsets.append(len(out))
        out += b"%d 0 obj\n%s\nendobj\n" % (number, body)
    xref = len(out)
    out += b"xref\n0 %d\n0000000000 65535 f \n" % (len(objects) + 1)
    out += b"".join(b"%010d 00000 n \n" % o for o in offsets)
    out += b"trailer\n<< /Size %d /Root 1 0 R >>\nstartxref\n%d\n%%%%EOF\n" % (len(objects) + 1, xref)
    return bytes(out)


def stream(info, data):
    return b"<< %s /Length %d >>\nstream\n" % (info, len(data)) + data + b"\nendstream"


def image(width, height, data, extra=b"/Filter /FlateDecode", space=b"/DeviceRGB"):
    return stream(b"/Type /XObject /Subtype /Image /Width %d /Height %d /ColorSpace %s /BitsPerComponent 8 %s"
                  % (width, height, space, extra), data)


def one_page(content, *objects, content_info=b"", resources=b"/XObject << /Im0 5 0 R >>"):
    """A page of 600 x 900 points; `objects` are numbered from 5."""
    return write([b"<< /Type /Catalog /Pages 2 0 R >>", b"<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
                  b"<< /Type /Page /Parent 2 0 R /MediaBox [0 0 600 900] /Contents 4 0 R /Resources << %s >> >>"
                  % resources, stream(content_info, content), *objects])


def green(width, height):
    return zlib.compress(b"\x00\xff\x00" * width * height, 1)


def nested(content, following=None):
    inner = b"/XObject << /F %d 0 R >>" % following if following else b""
    return stream(b"/Type /XObject /Subtype /Form /BBox [0 0 600 900] /Resources << %s >>" % inner, content)


def pdfs():
    """Name and bytes of PDFs of one page: green, for those that can be drawn."""
    bomb = linux.compressed_zeros(2048 << 20)
    yield "large-image", one_page(COVER, image(4960, 7016, green(4960, 7016)))
    yield "bomb-lying-size", one_page(COVER, image(10, 10, bomb))
    yield "bomb-in-mask", one_page(
        COVER, image(10, 10, green(10, 10), b"/Filter /FlateDecode /SMask 6 0 R"),
        image(BOMB_SIDE * 2, BOMB_SIDE, bomb, space=b"/DeviceGray"))
    # Four levels of forms, each drawing the next 100 times: a few hundred bytes, 100 million fills.
    draw = b"/F Do " * 100
    yield "slow", one_page(draw, nested(draw, 6), nested(draw, 7), nested(draw, 8), nested(b"0 1 0 rg 0 0 1 1 re f"),
                           resources=b"/XObject << /F 5 0 R >>")


def png(color, width=60, height=90):
    return linux.write_png(width, height, bytes.fromhex(color) * (width * height))


# In the order of an archive that was not made for reading; the pages are the first four colors.
ENTRIES = [
    ("chapter 10/1.png", png("0000ff")),
    ("notes.txt", b"not an image"),
    ("__MACOSX/chapter 3/._1.png", b"metadata"),
    ("chapter 3/.hidden.png", png("ffffff")),
    ("chapter 3/10.PNG", png("00ff00")),
    ("chapter 3/2.png", png("ff0000")),
    ("../../outside.png", png("ffff00")),
]


def archives(out):
    with zipfile.ZipFile(out / "order.cbz", "w", zipfile.ZIP_DEFLATED) as file:
        for name, data in ENTRIES:
            file.writestr(name, data)
    shutil.copy(out / "order.cbz", out / "really-a-zip.cbr")
    (out / "truncated.cbz").write_bytes((out / "order.cbz").read_bytes()[:300])
    with tarfile.open(out / "order.cbt", "w") as file:
        for name, data in ENTRIES:
            entry = tarfile.TarInfo(name)
            entry.size = len(data)
            file.addfile(entry, io.BytesIO(data))
    # A page that claims 100000 x 100000 pixels, between two good ones.
    with zipfile.ZipFile(out / "bad-page.cbz", "w") as file:
        bomb = bytearray(png("ffffff"))
        bomb[16:24] = struct.pack(">II", 100_000, 100_000)
        bomb[29:33] = struct.pack(">I", zlib.crc32(bomb[12:29]))
        for name, data in (("1.png", png("ff0000")), ("2.png", bytes(bomb)), ("3.png", png("00ff00"))):
            file.writestr(name, data)
    (out / "empty.cbz").write_bytes(b"PK\x05\x06" + bytes(18))
    # The bsdtar and zip of macOS make what Python does not.
    with tempfile.TemporaryDirectory() as folder:
        for name, data in ENTRIES[:-1]:
            path = Path(folder, name)
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_bytes(data)
        subprocess.run(["/usr/bin/tar", "--format", "7zip", "-cf", out / "order.cb7", "-C", folder, "."], check=True)
        password = out / "password.cbz"
        password.unlink(missing_ok=True)
        subprocess.run(["/usr/bin/zip", "-qr", "-P", "secret", password, "."], cwd=folder, check=True)


def main():
    out = Path(sys.argv[1])
    out.mkdir(parents=True, exist_ok=True)
    linux.write_sample(out / "sample.cbz")   # also sample.cbr, sample.pdf and damaged.pdf
    for name, data in pdfs():
        (out / f"{name}.pdf").write_bytes(data)
    archives(out)


if __name__ == "__main__":
    main()
