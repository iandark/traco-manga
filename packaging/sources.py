#!/usr/bin/env python3
"""The source code that the licenses of the included components ask for: one file for each build,
published next to the package that has them.

  sources.py java BUILD_INFO OUTPUT        of the Java of the Flatpak or the Snap, on the system that built it
  sources.py runtime FOLDER NOTICES        downloads the sources of the parts of the AppImage's runtime and
                                           writes their notices, which go in the AppImage
  sources.py appimage FOLDER OUTPUT        of the AppImage. FOLDER is the one of build-appimage.sh, with the
                                           sources that it used, those of `runtime` and libraries.tsv

The packages of Ubuntu come from its own repositories, through APT, which checks their signatures, in the
exact versions that were used; whatever is not there any more, or does not match, stops the build.
distribution.py uses the second half of this file to check the result against the packages. Which
components need it, and why, is in packaging/licenses/README.md. Needs only Python 3.11+ and, to
collect, APT.
"""

import hashlib
import io
import os
import re
import subprocess
import sys
import tarfile
import tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
PACKAGING = ROOT / "packaging"
LICENSES = PACKAGING / "licenses"
LIBRARIES = "libraries.tsv"
# The libraries under the LGPL that build-appimage.sh compiles: the project each one comes from.
COMPILED = {"libgtk-4": "gtk", "libadwaita-1": "libadwaita"}

JAVA_README = """\
Source code of the Java that is in {package}.

It is under the GPL, version 2, with the Classpath Exception; the text is in jre/legal, in the package.

ubuntu/           The source package of Ubuntu that this Java was built from, whole: {source} {version}.
                  The .dsc lists its other files, with their sums. "dpkg-source -x" unpacks it and
                  "dpkg-buildpackage -b", inside it, builds it; debian/rules has the options.
java-runtime.sh   How the Java of the package was made from the one that Ubuntu distributes, with jlink.
                  No code was changed. {after}
"""
AFTER = {
    "flatpak": "flatpak-builder then takes the remaining symbols out of the\n                  libraries.",
    "snap": "Nothing else changes it.",
}
APPIMAGE_README = """\
Source code of the components of {package} whose licenses ask for it.

The notices and the texts of the licenses are in the AppImage, in usr/share/doc and
usr/share/common-licenses. "{package} --appimage-extract" unpacks it.

libraries.tsv       Every library in the AppImage: file, SHA-256, source package and version. "compiled" are
                    the ones that build-appimage.sh builds; the others are Ubuntu's, whose files the tool
                    linuxdeploy only changes to look for the others in the same folder.
build-appimage.sh   How the AppImage is made, with the options of GTK and libadwaita.
compiled/           GTK and libadwaita, as GNOME publishes them, and the change that is made to GTK.
ubuntu/             The source packages of the libraries of Ubuntu under the LGPL. The .dsc of each one lists
                    its other files, with their sums. "dpkg-source -x" unpacks it and "dpkg-buildpackage -b",
                    inside it, builds it.
runtime/            The program at the beginning of the AppImage: its own source, libfuse, under the LGPL, and
                    what else it is linked with.

To use a changed library: build it, extract the AppImage, replace the file in usr/lib and run
squashfs-root/AppRun. To make an AppImage again, use appimagetool.

To use a changed libfuse in the runtime: in type2-runtime, patches/libfuse has the change that the
project makes to it, scripts/common/install-dependencies.sh builds libfuse and squashfuse, and
scripts/build-runtime.sh links the runtime; scripts/docker/Dockerfile lists the packages of Alpine 3.21
that they need, musl, zstd, zlib and mimalloc among them. "appimagetool --runtime-file" uses the result.
"""


class Problem(Exception):
    """The sources are not the ones of the packages."""


def digest(data):
    return hashlib.sha256(data).hexdigest()


def table(path):
    """The lines of a .tsv file, without the comments."""
    return [line.split("\t") for line in path.read_text().splitlines() if line and not line.startswith("#")]


def runtime_parts():
    """The parts of the AppImage's runtime: name, version, license, notices, SHA-256 and address."""
    return [(*row[:3], row[3].split(), *row[4:]) for row in table(LICENSES / "appimage-runtime.tsv")]


def runtime_file(name, version, url):
    return f"{name}-{version}.tar.{url.rsplit('.', 1)[1]}"


def pinned(project):
    """Version and SHA-256 of a project that build-appimage.sh compiles, from the script itself."""
    script = (PACKAGING / "build-appimage.sh").read_text()
    if len(found := re.findall(rf"^build_library {project} (\S+) ([0-9a-f]{{64}}) ", script, re.M)) != 1:
        raise Problem(f"build-appimage.sh does not say which {project} it uses")
    return found[0]


def pinned_runtime():
    """Release and SHA-256 of the runtime that build-appimage.sh puts at the beginning of the AppImage."""
    form = r"/type2-runtime/releases/download/(\S+)/runtime-x86_64 \\\n\s+([0-9a-f]{64}) "
    if len(found := re.findall(form, (PACKAGING / "build-appimage.sh").read_text())) != 1:
        raise Problem("build-appimage.sh does not say which runtime it uses")
    return found[0]


def needs_source():
    """The names of the libraries whose license asks for their source."""
    return {row[0] for row in table(LICENSES / "appimage-libraries.tsv") if row[3:] == ["source"]}


def stem(name):
    return re.sub(r"\.so.*", "", name)


def runtime_notices(read):
    """The notices of the parts of the runtime, from their own sources. `read` gives the content of each file."""
    text = ["The program at the beginning of this AppImage, which mounts the rest, is the runtime of the\n"
            "AppImage project. It is linked statically with the other components below, each one under its own\n"
            "license. libfuse is under the LGPL, version 2.1: its source, and what is needed to link the runtime\n"
            "again with a changed one, are in the file of sources published with the AppImage.\n"]
    for name, version, terms, notices, _, url in runtime_parts():
        file = runtime_file(name, version, url)
        with tarfile.open(fileobj=io.BytesIO(read(file))) as tar:
            top = tar.getnames()[0].split("/")[0]
            try:
                found = [tar.extractfile(f"{top}/{notice}").read().decode() for notice in notices]
            except (KeyError, AttributeError):
                raise Problem(f"{file} does not have {' and '.join(notices)}") from None
        text.append(f"{'=' * 80}\n{name} {version}: {terms}\n{url}\n\n" + "\n".join(found))
    return "\n".join(text)


# --- Collecting ---------------------------------------------------------------


def run(*command, **options):
    done = subprocess.run([str(c) for c in command], stdout=subprocess.PIPE, text=True, env={**os.environ, "LC_ALL": "C"}, **options)
    if done.returncode:
        raise Problem(f"{command[0]} ended with code {done.returncode}: {' '.join(map(str, command))}")
    return done.stdout


def download(url, checksum, path):
    path.parent.mkdir(parents=True, exist_ok=True)
    run(PACKAGING / "download.sh", url, checksum, path)


class Ubuntu:
    """The source packages of the repositories that this system uses, in a configuration of APT of its
    own: it does not need root, and nothing changes in the system."""

    def __init__(self, folder):
        self.folder = folder
        for name in ("lists/partial", "cache/archives/partial"):
            (folder / name).mkdir(parents=True)
        system = Path(os.environ.get("APT_SOURCES", "/etc/apt/sources.list.d")) / "ubuntu.sources"
        # GitHub's runners have a list of mirrors in place of the address; `--print-uris` would repeat it.
        text = re.sub(r"(?m)^URIs: mirror\+file:.*$", "URIs: http://archive.ubuntu.com/ubuntu/", system.read_text())
        (folder / "ubuntu.sources").write_text(re.sub(r"(?m)^Types:.*$", "Types: deb-src", text))
        self.options = [f"-o{name}={value}" for name, value in {
            "Dir::Etc::sourcelist": folder / "ubuntu.sources", "Dir::Etc::sourceparts": "/dev/null",
            "Dir::State::lists": folder / "lists", "Dir::Cache": folder / "cache", "APT::Sandbox::User": "root"}.items()]
        run("apt-get", *self.options, "update", "--error-on=any")

    def fetch(self, source, version, folder):
        """Every file of a source package, with the sums that the signed index of the repository has."""
        stanzas = run("apt-cache", *self.options, "showsrc", "--only-source", source).split("\n\n")
        stanza = next((s for s in stanzas if fields(s).get("Version") == version and fields(s).get("Package") == source), None)
        if not stanza:
            raise Problem(f"Ubuntu does not have the source of {source} {version}")
        sums = {name: checksum for checksum, _, name in checksums(stanza)}
        addresses = run("apt-get", *self.options, "source", "--only-source", "--print-uris", "-qq", f"{source}={version}")
        found = dict(reversed(pair) for pair in re.findall(r"^'(\S+)' (\S+) ", addresses, re.M))
        if not sums or set(found) != set(sums):
            raise Problem(f"The files of {source} {version} are not the ones of the index: {', '.join(sorted(set(found) ^ set(sums)))}")
        for name in sorted(sums):
            download(found[name], sums[name], folder / name)


def fields(text):
    """The fields of one line of a stanza of Debian."""
    return dict(re.findall(r"^([A-Za-z0-9-]+): (.*?)\s*$", text, re.M))


def checksums(text):
    """(SHA-256, size, name) of each file that a stanza, or a .dsc, lists."""
    block = re.search(r"^Checksums-Sha256:[ \t]*\n((?: .*(?:\n|$))+)", text, re.M)
    return [tuple(line.split()) for line in block[1].splitlines()] if block else []


def folder_of(source, version):
    return f"ubuntu/{source}_{version.replace(':', '%3a')}"


def write(output, content):
    """One file with everything, in a folder with its name. The same content always gives the same file."""
    date = int(os.environ.get("SOURCE_DATE_EPOCH") or run("git", "-C", ROOT, "log", "-1", "--format=%ct"))
    # Not compressed: almost everything inside already is.
    with tarfile.open(output, "w", format=tarfile.GNU_FORMAT) as tar:
        for name, data in sorted(content.items()):
            data = data.encode() if isinstance(data, str) else data
            entry = tarfile.TarInfo(f"{output.stem}/{name}")
            entry.size, entry.mtime, entry.mode = len(data), date, 0o755 if name.endswith(".sh") else 0o644
            tar.addfile(entry, io.BytesIO(data))
    print(f"{output.name}: {len(content)} files, {output.stat().st_size // 1000000} MB")


def files(folder):
    return {str(path.relative_to(folder)): path.read_bytes() for path in folder.rglob("*") if path.is_file()}


def java_of(info):
    """Source package and version of the Java, from the text of a BUILD_INFO."""
    if not (origin := re.search(r"^java-origin package \S+ \S+ \S+ source (\S+) (\S+)$", info, re.M)):
        raise Problem("The Java is not from a package of Ubuntu, so its source is not known. Use openjdk-21-jdk-headless")
    return origin.groups()


def package_of(output):
    """The package that a file of sources is of, from its name: traco-vVERSION-KIND-sources.tar."""
    if not (match := re.fullmatch(r"(traco-v.+)-(appimage|flatpak|snap)-sources\.tar", output.name)):
        raise Problem(f"Not the name of a file of sources: {output.name}")
    kind = match[2]
    return kind, f"{match[1]}-x86_64.{'AppImage' if kind == 'appimage' else kind}"


def collect_java(info, output):
    kind, package = package_of(output)
    source, version = java_of(info.read_text())
    with tempfile.TemporaryDirectory() as scratch:
        work = Path(scratch)
        Ubuntu(work / "apt").fetch(source, version, work / "out" / folder_of(source, version))
        write(output, {**files(work / "out"), "java-runtime.sh": (PACKAGING / "java-runtime.sh").read_bytes(),
                       "README.txt": JAVA_README.format(package=package, source=source, version=version, after=AFTER[kind])})


def collect_runtime(folder, notices):
    for name, version, _, _, checksum, url in runtime_parts():
        download(url, checksum, folder / "runtime" / runtime_file(name, version, url))
    notices.parent.mkdir(parents=True, exist_ok=True)
    notices.write_text(runtime_notices(lambda name: (folder / "runtime" / name).read_bytes()))


def collect_appimage(folder, output):
    content = {LIBRARIES: (folder / LIBRARIES).read_bytes(), "build-appimage.sh": (PACKAGING / "build-appimage.sh").read_bytes(),
               "README.txt": APPIMAGE_README.format(package=package_of(output)[1])}
    content |= {f"runtime/{name}": data for name, data in files(folder / "runtime").items()}
    for project in COMPILED.values():
        name = f"{project}-{pinned(project)[0]}"
        content[f"compiled/{name}.tar.xz"] = (folder / f"{name}.tar.xz").read_bytes()
        if (patch := LICENSES / f"{name}.patch").is_file():
            content[f"compiled/{name}.patch"] = patch.read_bytes()
    with tempfile.TemporaryDirectory() as scratch:
        work = Path(scratch)
        ubuntu = Ubuntu(work / "apt")
        for source, version in sorted(ubuntu_sources(table(folder / LIBRARIES))):
            ubuntu.fetch(source, version, work / "out" / folder_of(source, version))
        write(output, {**content, **files(work / "out")})


def ubuntu_sources(libraries):
    """The packages of Ubuntu, with their versions, of the libraries whose license asks for the source."""
    needed = needs_source()
    return {(source, version) for name, _, source, version in libraries if stem(name) in needed and source != "compiled"}


# --- Checking -----------------------------------------------------------------


class Bundle:
    """A file of sources, read whole: only regular files, inside its own folder, none of them twice."""

    def __init__(self, path):
        self.name, self.content = path.name, {}
        try:
            with tarfile.open(path, "r:") as tar:
                for entry in tar:
                    top, _, name = entry.name.partition("/")
                    if not entry.isfile() or top != path.stem or not name or ".." in name.split("/") or name in self.content:
                        raise Problem(f"{path.name}: unexpected entry: {entry.name}")
                    self.content[name] = tar.extractfile(entry).read()
        except (OSError, tarfile.TarError) as exc:
            raise Problem(f"Cannot read {path.name}: {exc}") from None

    def read(self, name):
        if name not in self.content:
            raise Problem(f"{self.name} does not have {name}")
        return self.content[name]

    def require(self, name, checksum):
        if digest(self.read(name)) != checksum:
            raise Problem(f"{self.name}: {name} is not the file that was used")

    def require_same(self, name, original):
        if self.read(name) != original.read_bytes():
            raise Problem(f"{self.name}: {name} is not the one of this source: {original.name}")

    def require_package(self, source, version):
        """A source package of Ubuntu: its .dsc, of this very version, and exactly the files that it lists."""
        folder = folder_of(source, version) + "/"
        found = {name.removeprefix(folder): data for name, data in self.content.items() if name.startswith(folder)}
        if len(dsc := [name for name in found if name.endswith(".dsc")]) != 1:
            raise Problem(f"{self.name} does not have the source of {source} {version}")
        text = found.pop(dsc[0]).decode()
        if (fields(text).get("Source"), fields(text).get("Version")) != (source, version):
            raise Problem(f"{self.name}: {dsc[0]} is not of {source} {version}")
        listed = {name: (checksum, int(size)) for checksum, size, name in checksums(text)}
        if not any(".tar." in name for name in listed) or set(listed) != set(found):
            raise Problem(f"{self.name}: the files of {source} {version} are not the ones of its .dsc: "
                          f"{', '.join(sorted(set(listed) ^ set(found))) or 'none'}")
        if wrong := [name for name, data in found.items() if (digest(data), len(data)) != listed[name]]:
            raise Problem(f"{self.name}: does not match its .dsc: {', '.join(sorted(wrong))}")


def main(argv=None):
    arguments = sys.argv[1:] if argv is None else argv
    commands = {"java": collect_java, "runtime": collect_runtime, "appimage": collect_appimage}
    if len(arguments) != 3 or arguments[0] not in commands:
        print(__doc__, file=sys.stderr)
        return 2
    try:
        commands[arguments[0]](*map(Path, arguments[1:]))
    except (Problem, OSError) as exc:
        print(f"Error: {exc}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
