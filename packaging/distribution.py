#!/usr/bin/env python3
"""Refuses to publish while anything is owed to the licenses of the third-party components.

  distribution.py          before the builds: is there a check for every obligation?
  distribution.py FOLDER   before publishing: do the files of the release pass all of them?

Exit code 0 only if nothing is owed. The obligations are in packaging/licenses/distribution.toml;
builds, tests and validations by hand do not depend on them. There is no option, variable or
field that skips one: a missing or invalid file, an unknown obligation or a check that fails
in any way also refuses, and so does one without the programs it needs. Needs Python 3.11+ and,
for the files, TOOLS. Nothing of the packages runs, except the tarball's installer, which has to be
the one of this source.
"""

import contextlib
import io
import re
import shutil
import struct
import subprocess
import sys
import tarfile
import tempfile
import tomllib
from pathlib import Path

import release_files
import sources

PACKAGING = Path(__file__).resolve().parent
LICENSES = PACKAGING / "licenses"
REGISTER = LICENSES / "distribution.toml"
# In Ubuntu: libarchive-tools, squashfs-tools, flatpak, ostree and patch.
TOOLS = ("bsdtar", "unsquashfs", "flatpak", "ostree", "patch")
FIELDS = {"id": str, "component": str, "formats": list, "missing": str, "needed": str, "basis": list}
# So that deleting an entry, or the file, does not settle it.
KNOWN = {"java-source", "appimage-gtk-changes", "appimage-library-sources", "appimage-runtime",
         "crate-attribution", "installed-notices"}


# --- The packages --------------------------------------------------------------


def run(*command, cwd=None):
    if not shutil.which(command[0]):
        raise release_files.Problem(f"{command[0]} is not installed; needed: {', '.join(TOOLS)}")
    done = subprocess.run([str(c) for c in command], capture_output=True, text=True, cwd=cwd)
    if done.returncode:
        raise release_files.Problem(f"{command[0]} ended with code {done.returncode}: {done.stderr.strip()[-500:]}")
    return done.stdout


def runtime_size(appimage):
    """Where the runtime at the beginning of an AppImage ends: after the table of sections of its ELF."""
    with open(appimage, "rb") as file:
        header = file.read(64)
    if len(header) < 64 or header[:5] != b"\x7fELF\x02":
        raise release_files.Problem(f"{appimage.name} is not an AppImage")
    table, = struct.unpack_from("<Q", header, 40)
    size, count = struct.unpack_from("<HH", header, 58)
    return table + size * count


def unpack(fmt, package, scratch):
    """The folder with usr/, share/ or whatever the user gets, installed as each format does."""
    root = scratch / "root"
    if fmt in ("deb", "rpm", "tarball"):
        root.mkdir()
        if fmt == "deb":
            run("bsdtar", "-xf", package, "-C", scratch)
            package, = scratch.glob("data.tar*")
        run("bsdtar", "-xf", package, "-C", root)
    elif fmt == "flatpak":
        repo = scratch / "repo"
        run("ostree", "init", f"--repo={repo}", "--mode=bare-user-only")
        run("flatpak", "build-import-bundle", repo, package)
        ref, = run("ostree", "refs", f"--repo={repo}").split()
        run("ostree", "checkout", f"--repo={repo}", "--user-mode", "--subpath=/files", ref, root)
    else:
        offset = runtime_size(package) if fmt == "appimage" else 0
        run("unsquashfs", "-no-progress", "-no-xattrs", "-offset", offset, "-dest", root, package)
    if fmt == "tarball":
        bundle, = root.iterdir()
        same(bundle / "install-release.sh", PACKAGING.parent / "linux/install-release.sh")
        run("sh", bundle / "install-release.sh", scratch / "installed")
        root = scratch / "installed"
    return root


@contextlib.contextmanager
def unpacked(folder, fmt):
    package = folder / release_files.artifacts(version())[fmt]
    if not package.is_file():
        raise release_files.Problem(f"{package.name} is not there")
    with tempfile.TemporaryDirectory() as scratch:
        yield unpack(fmt, package, Path(scratch))


def version():
    return release_files.checkout()[0]


def content(path):
    """What is in a file of a package: a link would be of what is outside it."""
    if path.is_symlink() or not path.is_file() or not path.stat().st_size:
        raise release_files.Problem(f"{path.name} is not in the package, or is empty: {'/'.join(path.parts[-5:])}")
    return path.read_bytes()


def same(path, original):
    if content(path) != original.read_bytes():
        raise release_files.Problem(f"{path.name} in the package is not the one of this source, {original.relative_to(PACKAGING.parent)}")


def bundle_of(folder, kind):
    return sources.Bundle(folder / release_files.sources(version())[kind])


def notices(root, fmt):
    """The folder with Traçô's own notices."""
    return root / ("share" if fmt in ("flatpak", "tarball") else "usr/share") / "doc/traco"


# Traçô's own license and notices, in every package.
OWN = PACKAGING.parent / "LICENSE", PACKAGING.parent / "NOTICE", LICENSES / "copyright"


# --- The checks ----------------------------------------------------------------

# In place of a name: "<year> <owner>". Not an address, "<name@example.org>".
MODEL = re.compile(r"<[^<>@\n]*\b(?:year|owner|holders?|author)\b[^<>@\n]*>", re.I)
ATTRIBUTED = {"alloc-stdlib": "Copyright (c) 2016 Dropbox, Inc.", "brotli-decompressor": "Copyright (c) 2016 Dropbox, Inc."}
CRATE = re.compile(r"^  ([A-Za-z0-9_-]+) (\d+\.\d+\.\d\S*)$", re.M)


def installed_notices(folder):
    """In every format, once installed: Traçô's own files, the ones of this source, and the third-party notices."""
    for fmt in release_files.artifacts(""):
        with unpacked(folder, fmt) as root:
            for original in OWN:
                same(notices(root, fmt) / original.name, original)
            content(notices(root, fmt) / "third-party.txt")


def crate_attribution(folder):
    """In every format, the notices of the same crates, those of Cargo.lock, with the names of their authors."""
    locked = {(p["name"], p["version"]) for p in tomllib.loads((PACKAGING.parent / "linux/Cargo.lock").read_text())["package"]}
    found = {}
    for fmt in release_files.artifacts(""):
        with unpacked(folder, fmt) as root:
            found[fmt] = content(notices(root, fmt) / "third-party.txt").decode()
        if model := MODEL.search(found[fmt]):
            raise release_files.Problem(f"{fmt}: third-party.txt has {model[0]!r} in place of a name")
        crates = set(CRATE.findall(found[fmt]))
        if strange := crates - locked:
            raise release_files.Problem(f"{fmt}: third-party.txt is not of this Cargo.lock: {min(strange)}")
        for name, notice in ATTRIBUTED.items():
            texts = [text for text in re.split(r"^={80}$", found[fmt], flags=re.M) if name in dict(CRATE.findall(text))]
            if not texts or not all(notice in text for text in texts):
                raise release_files.Problem(f"{fmt}: third-party.txt does not have the notice of {name}: {notice}")
    if different := [fmt for fmt, text in found.items() if text != found["deb"]]:
        raise release_files.Problem(f"third-party.txt is not the same in: deb, {', '.join(different)}")


def java_source(folder):
    """The source of the very Java that is in the package, and how it was reduced."""
    for kind, info_file in release_files.INFO_FILES.items():
        release_files.check_info(kind, folder / info_file)
        info = dict(line.split(" ", 1) for line in (folder / info_file).read_text().splitlines() if line.startswith("java-"))
        with unpacked(folder, kind) as root:
            library = root / "jre/lib/server/libjvm.so"
            machine = content(library)
            if f"sha256:{sources.digest(machine)}" != info["java-libjvm-embedded"].strip():
                raise release_files.Problem(f"{info_file} is not of the Java in the {kind}: another libjvm.so")
            if info["java-version"].strip().encode() not in machine:
                raise release_files.Problem(f"The Java in the {kind} does not say that it is {info['java-version']}")
            legal = root / "jre/legal/java.base"
            if b"GNU General Public License" not in content(legal / "LICENSE") or b"CLASSPATH" not in content(legal / "ASSEMBLY_EXCEPTION").upper():
                raise release_files.Problem(f"The {kind} does not have the license of Java")
        bundle = bundle_of(folder, kind)
        bundle.require_package(*sources.java_of((folder / info_file).read_text()))
        bundle.require_same("java-runtime.sh", PACKAGING / "java-runtime.sh")
        bundle.read("README.txt")


def appimage_gtk_changes(folder):
    """GTK's original source, the change, which applies to it, and the notice of it next to the library."""
    bundle = bundle_of(folder, "linux")
    number, checksum = sources.pinned("gtk")
    name = f"gtk-{number}"
    patch = LICENSES / f"{name}.patch"
    bundle.require(f"compiled/{name}.tar.xz", checksum)
    bundle.require_same(f"compiled/{patch.name}", patch)
    bundle.require_same("build-appimage.sh", PACKAGING / "build-appimage.sh")
    changed = re.findall(r"^\+\+\+ b/(\S+)", patch.read_text(), re.M)
    with tempfile.TemporaryDirectory() as scratch, tarfile.open(fileobj=io.BytesIO(bundle.read(f"compiled/{name}.tar.xz"))) as tar:
        for file in changed:
            (Path(scratch) / file).parent.mkdir(parents=True, exist_ok=True)
            (Path(scratch) / file).write_bytes(tar.extractfile(f"{name}/{file}").read())
        run("patch", f"--directory={scratch}", "--strip=1", "--fuzz=0", "--batch", "--forward", f"--input={patch}")
        license_text = tar.extractfile(f"{name}/COPYING").read()
    with unpacked(folder, "appimage") as root:
        same(root / f"usr/share/doc/{name}/traco.patch", patch)
        if content(root / f"usr/share/doc/{name}/copyright") != license_text:
            raise release_files.Problem(f"The AppImage does not have the license of {name}")
        if f"{name} https://download.gnome.org/sources/, changed".encode() not in content(notices(root, "appimage") / "library-sources.txt"):
            raise release_files.Problem("library-sources.txt does not say that GTK was changed")


def appimage_library_sources(folder):
    """Every library that is in the AppImage, by its content, and the source of each one that needs it."""
    bundle = bundle_of(folder, "linux")
    listed = {}
    for line in bundle.read(sources.LIBRARIES).decode().splitlines():
        name, checksum, source, number = line.split("\t")
        if name in listed:
            raise release_files.Problem(f"{sources.LIBRARIES}: {name} appears twice")
        listed[name] = checksum, source, number
    reviewed = {row[0]: row[1] for row in sources.table(LICENSES / "appimage-libraries.tsv")}
    with unpacked(folder, "appimage") as root:
        found = {str(path.relative_to(root / "usr/lib")) if path.is_relative_to(root / "usr/lib") else str(path): sources.digest(path.read_bytes())
                 for path in root.rglob("*") if ".so" in path.name and path.is_file() and not path.is_symlink()}
        promised = content(notices(root, "appimage") / "library-sources.txt").decode()
    if found != {name: entry[0] for name, entry in listed.items()}:
        wrong = {name for name in {*found, *listed} if found.get(name) != listed.get(name, (None,))[0]}
        raise release_files.Problem(f"{sources.LIBRARIES} is not of the libraries in the AppImage: {', '.join(sorted(wrong))}")
    if release_files.sources(version())["linux"] not in promised:
        raise release_files.Problem("library-sources.txt does not say where the sources are")
    if wrong := [name for name in found if reviewed.get(sources.stem(name)) != "allowed"]:
        raise release_files.Problem(f"Libraries without a review: {', '.join(sorted(wrong))}")
    needed = sources.needs_source()
    for name, (_, source, number) in sorted(listed.items()):
        if sources.stem(name) not in needed:
            continue
        if source != "compiled":
            bundle.require_package(source, number)
        elif project := sources.COMPILED.get(sources.stem(name)):
            number, checksum = sources.pinned(project)
            bundle.require(f"compiled/{project}-{number}.tar.xz", checksum)
        else:
            raise release_files.Problem(f"{name}: compiled from an unknown source")


def appimage_runtime(folder):
    """The runtime at the beginning of the AppImage is the one whose parts are listed; their notices are in
    the AppImage, and their sources, next to it."""
    appimage = folder / release_files.artifacts(version())["appimage"]
    with open(appimage, "rb") as file:
        runtime = bytearray(file.read(runtime_size(appimage)))
    # appimagetool writes there the MD5 of the AppImage; in the original, it is empty.
    start, size = section(runtime, b".digest_md5")
    runtime[start:start + size] = bytes(size)
    release, checksum = sources.pinned_runtime()
    parts = sources.runtime_parts()
    if sources.digest(runtime) != checksum:
        raise release_files.Problem("The runtime of the AppImage is not the one of build-appimage.sh")
    if ("type2-runtime", release) not in {part[:2] for part in parts}:
        raise release_files.Problem("appimage-runtime.tsv is not of the runtime of build-appimage.sh")
    bundle = bundle_of(folder, "linux")
    for name, number, _, _, checksum, url in parts:
        bundle.require(f"runtime/{sources.runtime_file(name, number, url)}", checksum)
    with unpacked(folder, "appimage") as root:
        if content(root / "usr/share/doc/appimage-runtime/copyright").decode() != sources.runtime_notices(lambda name: bundle.read(f"runtime/{name}")):
            raise release_files.Problem("The AppImage does not have the notices of the parts of its runtime")


def section(elf, wanted):
    """Where a section of a 64-bit ELF is: start and size."""
    table, = struct.unpack_from("<Q", elf, 40)
    size, count, names = struct.unpack_from("<HHH", elf, 58)
    headers = [struct.unpack_from("<IIQQQQ", elf, table + size * n) for n in range(count)]
    for name, _, _, _, start, length in headers:
        first = headers[names][4] + name
        if elf[first:elf.index(b"\0", first)] == wanted:
            return start, length
    raise release_files.Problem(f"The runtime does not have the section {wanted.decode()}")


# The only way to settle an obligation: id -> function(folder), which finds in the files of the
# release what the entry asks for. If it is all there, the function ends and returns nothing (None);
# if not, it raises release_files.Problem. Anything else that it returns, even True, refuses: it was
# written for another contract. The files it needs also go in release_files.py, to have their sums
# checked with the others.
CHECKS = {"java-source": java_source, "appimage-gtk-changes": appimage_gtk_changes,
          "appimage-library-sources": appimage_library_sources, "appimage-runtime": appimage_runtime,
          "crate-attribution": crate_attribution, "installed-notices": installed_notices}


def load(path):
    """The obligations, or a Problem if the file is not exactly what it should be."""
    try:
        content = tomllib.loads(path.read_text())
    except (OSError, ValueError) as exc:
        raise release_files.Problem(f"Cannot read the distribution obligations: {exc}") from None
    entries = content.get("obligation")
    if set(content) != {"obligation"} or not isinstance(entries, list):
        raise release_files.Problem(f"{path.name}: expected only [[obligation]] entries")
    formats = set(release_files.artifacts(""))
    for entry in entries:
        if not isinstance(entry, dict) or set(entry) != set(FIELDS):
            raise release_files.Problem(f"{path.name}: an obligation must have exactly: {', '.join(FIELDS)}")
        for field, kind in FIELDS.items():
            values = entry[field] if kind is list else [entry[field]]
            if not isinstance(entry[field], kind) or not values or not all(isinstance(v, str) and v.strip() for v in values):
                raise release_files.Problem(f"{path.name}: invalid {field} in {entry['id']!r}")
        if unknown := set(entry["formats"]) - formats:
            raise release_files.Problem(f"{path.name}: unknown formats in {entry['id']}: {', '.join(sorted(unknown))}")
    ids = [entry["id"] for entry in entries]
    if len(set(ids)) != len(ids) or not KNOWN <= set(ids):
        raise release_files.Problem(f"{path.name}: repeated or missing obligations; missing: "
                                    f"{', '.join(sorted(KNOWN - set(ids))) or 'none'}")
    return entries


def owed(entries, folder=None):
    """(obligation, reason) of each one not settled. Without a folder, only of those without a check."""
    pending = []
    for entry in entries:
        if entry["id"] not in CHECKS:
            pending.append((entry, entry["missing"]))
            continue
        check = CHECKS[entry["id"]]
        if not callable(check):
            pending.append((entry, f"its check is not a function: {check!r}"))
        elif folder:
            try:
                answer = check(folder)
            except (Exception, SystemExit) as exc:   # whatever it is, even exit(0), it was not proved
                pending.append((entry, f"its check failed: {type(exc).__name__}: {exc}"))
            else:
                if answer is not None:
                    pending.append((entry, f"its check returned {answer!r}, instead of nothing"))
    return pending


def main(argv=None):
    arguments = sys.argv[1:] if argv is None else argv
    if len(arguments) > 1 or any(a.startswith("-") for a in arguments):
        print(__doc__, file=sys.stderr)
        return 2
    folder = Path(arguments[0]).absolute() if arguments else None
    try:
        if folder and not folder.is_dir():
            raise release_files.Problem(f"Not a folder: {folder}")
        pending = owed(load(REGISTER), folder)
    except release_files.Problem as exc:
        print(f"PUBLICATION BLOCKED: {exc}", file=sys.stderr)
        return 1
    if pending:
        print(f"PUBLICATION BLOCKED: {len(pending)} distribution obligations are pending. Builds, tests and "
              "validations by hand go on as usual.", file=sys.stderr)
        for entry, reason in pending:
            print(f"\n- {entry['id']} ({', '.join(entry['formats'])}): {entry['component']}\n  Problem: {reason}."
                  f"\n  Needed: {entry['needed']}.", file=sys.stderr)
        print("\nSee packaging/licenses/README.md.", file=sys.stderr)
        return 1
    print("Distribution obligations: " + ("met by these files" if folder else "every one has a check"))
    return 0


if __name__ == "__main__":
    sys.exit(main())
