#!/usr/bin/env python3
"""Renders the same pages with Core Graphics and hayro and compares the results.

usage: compare.py RENDER_CG RENDER_HAYRO WORK_DIR [PDF...]

The corpus is the one of the Linux release tests, plus files that lie about their images.
Each page runs in its own process, with the limit of memory of the Linux helper and 20 s.
"""
import os
import re
import signal
import struct
import subprocess
import sys
import time
import zlib
from pathlib import Path

ROOT = Path(__file__).resolve().parents[3]
sys.path.insert(0, str(ROOT / "packaging/release-test"))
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


def repeated(chunk, times):
    packer = zlib.compressobj(9)
    return b"".join(packer.compress(chunk) for _ in range(times)) + packer.flush()


def extra_cases():
    """(name, expected color, or "!" when the page must fail, PDF)."""
    bomb = linux.compressed_zeros(2048 << 20)
    yield "imagem-10mpx", "00ff00", one_page(COVER, image(2600, 3900, green(2600, 3900)))
    yield "imagem-35mpx-600dpi", "00ff00", one_page(COVER, image(4960, 7016, green(4960, 7016)))
    yield "imagem-em-form", "00ff00", one_page(
        b"/Im0 Do", stream(b"/Type /XObject /Subtype /Form /BBox [0 0 600 900] "
                           b"/Resources << /XObject << /Im0 6 0 R >> >>", COVER), image(100, 150, green(100, 150)))
    yield "bomba-10x10-declarado", "", one_page(COVER, image(10, 10, bomb))
    yield "bomba-em-smask", "!", one_page(
        COVER, image(10, 10, green(10, 10), b"/Filter /FlateDecode /SMask 6 0 R"),
        image(BOMB_SIDE * 2, BOMB_SIDE, bomb, space=b"/DeviceGray"))
    yield "bomba-em-form", "!", one_page(
        b"/Im0 Do", stream(b"/Type /XObject /Subtype /Form /BBox [0 0 600 900] "
                           b"/Resources << /XObject << /Im0 6 0 R >> >>", COVER), image(BOMB_SIDE, BOMB_SIDE, bomb))
    # Something to draw after 2 GiB of spaces: a blank page would be wrong.
    spaces = zlib.compressobj(9)
    content = b"".join(spaces.compress(b" " * (1 << 20)) for _ in range(2048))
    content += spaces.compress(b"0 1 0 rg 0 0 600 900 re f") + spaces.flush()
    yield "bomba-no-conteudo", "", one_page(content, content_info=b"/Filter /FlateDecode",
                                             resources=b"")
    yield "pagina-lenta", "!", one_page(repeated(b"0 1 0 rg 0 0 600 900 re f\n" * 10000, 1000),
                                        content_info=b"/Filter /FlateDecode", resources=b"")
    # A JPEG whose header says 65500 x 65500 while the dictionary says 10 x 10.
    jpeg = bytearray((linux.FIXTURES / "cmyk.jpg").read_bytes())
    at = next(i for i in range(len(jpeg)) if jpeg[i] == 0xFF and jpeg[i + 1] in (0xC0, 0xC2))
    jpeg[at + 5:at + 9] = struct.pack(">HH", 65500, 65500)
    yield "bomba-em-jpeg", "!", one_page(COVER, image(10, 10, bytes(jpeg), b"/Filter /DCTDecode", b"/DeviceCMYK"))


def render(tool, pdf, page, out, limited):
    out.unlink(missing_ok=True)
    started = time.monotonic()
    command = ["/usr/bin/time", "-l", tool, str(pdf), str(page), str(out), "1" if limited else "0"]
    process = subprocess.Popen(command, stdout=subprocess.DEVNULL, stderr=subprocess.PIPE, text=True,
                               start_new_session=True)
    try:
        log = process.communicate(timeout=20)[1]
    except subprocess.TimeoutExpired:
        os.killpg(process.pid, signal.SIGKILL)
        process.communicate()
        return "tempo", 20000, 0
    peak = re.search(r"(\d+)\s+peak memory footprint", log)
    inside = re.search(r"render_ms ([\d.]+)", log)   # without the time to start and to write the file
    took = float(inside[1]) if inside else (time.monotonic() - started) * 1000
    code = process.returncode
    status = {0: "ok", 4: "danificado", 5: "recusado"}.get(code, f"morreu({code})")
    if "command terminated abnormally" in log:
        status = "abortou"
    return status, took, int(peak[1]) >> 20 if peak else 0


def load(path):
    data = path.read_bytes()
    head, body = data.split(b"\n", 1)
    _, width, height, _ = head.split()
    return int(width), int(height), body


def color(path):
    width, height, body = load(path)
    at = (height // 2 * width + width // 2) * 3
    return body[at:at + 3].hex()


def difference(a, b):
    """Mean difference of the channels and share of samples that differ by more than 32."""
    (wa, ha, da), (wb, hb, db) = load(a), load(b)
    if abs(wa - wb) > 1 or abs(ha - hb) > 1:
        return f"tamanhos {wa}x{ha} e {wb}x{hb}"
    total = far = count = 0
    for y in range(0, min(ha, hb), 5):
        ra, rb = da[y * wa * 3:(y + 1) * wa * 3:5], db[y * wb * 3:(y + 1) * wb * 3:5]
        for p, q in zip(ra, rb):
            d = abs(p - q)
            total, far, count = total + d, far + (d > 32), count + 1
    return f"média {total / count:.2f}, distantes {100 * far / count:.2f}%"


def near(found, wanted):
    return all(abs(int(found[i:i + 2], 16) - int(wanted[i:i + 2], 16)) <= 12 for i in (0, 2, 4))


def main():
    cg, hayro, work = sys.argv[1], sys.argv[2], Path(sys.argv[3])
    work.mkdir(parents=True, exist_ok=True)
    cases = []
    sample = work / "sample.pdf"
    linux.write_sample(work / "sample.cbz")
    cases += [(name, "!" if want[0] == "!" else want, sample, i) for i, (name, want) in enumerate(linux.PDF_PAGES)]
    cases.append(("damaged", "", work / "damaged.pdf", 0))
    for name, want, data in extra_cases():
        path = work / f"{name}.pdf"
        path.write_bytes(data)
        cases.append((name, want, path, 0))
    print(f"{'caso':24}{'esperado':10}" + "".join(f"{n:>12}{'ms':>7}{'MiB':>6}{'cor':>8}  " for n in ("CG", "hayro")))
    for name, want, pdf, page in cases:
        line = f"{name:24}{want or '-':10}"
        for label, tool in (("cg", cg), ("hayro", hayro)):
            out = work / f"{name}.{label}.ppm"
            status, took, peak = render(tool, pdf, page, out, True)
            found = color(out) if status == "ok" else ""
            wrong = status == "ok" and (want == "!" or want and not near(found, want)) or status != "ok" and want[:1] not in ("!", "")
            line += f"{status:>12}{took:7.0f}{peak:6}{found:>8}{' X' if wrong else '  '}"
        print(line, flush=True)
    for arg in sys.argv[4:]:
        outs = [work / f"real.{label}.ppm" for label in ("cg", "hayro")]
        got = [render(tool, arg, 0, out, True) for tool, out in zip((cg, hayro), outs)]
        same = difference(*outs) if all(g[0] == "ok" for g in got) else ""
        print(f"{Path(arg).name[:40]:42}" + "  ".join(f"{s} {t:.0f} ms {p} MiB" for s, t, p in got), same, flush=True)


if __name__ == "__main__":
    main()
