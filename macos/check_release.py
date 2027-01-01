#!/usr/bin/env python3
"""Checks the disk image that release.sh made, as whoever downloads it gets it.

usage: check_release.py FOLDER [--notarized] [--run] [--server] [--identifier ID]

  --notarized  also that Apple notarized it: without that, macOS refuses it in another computer
  --run        installs the app in a new folder and opens a comic with it
  --server     and then starts the library: Java and Suwayomi-Server, which it downloads (183 MB)

Only standard Python and the programs of macOS. With --run, the app uses its real container, unless the
image was made with another APP_IDENTIFIER, which --identifier then names.
"""
import argparse
import contextlib
import hashlib
import plistlib
import re
import shutil
import subprocess
import sys
import tarfile
import tempfile
import time
import tomllib
from pathlib import Path

HERE = Path(__file__).resolve().parent
ROOT = HERE.parent
sys.path.insert(0, str(ROOT / "packaging/release-test"))
import release_test as samples  # noqa: E402

ARCH, OLDEST = "arm64", "15.0"
# What each program may do, by its place in Contents. Everything else: nothing.
ENTITLEMENTS = {"MacOS/Traco": "Traco", "XPCServices/Decoder.xpc/Contents/MacOS/Decoder": "Decoder",
                f"Resources/java/{ARCH}/bin/java": "Java"}
PROGRAMS = {*ENTITLEMENTS, "MacOS/Supervisor", f"Resources/java/{ARCH}/lib/jspawnhelper"}


class Problem(Exception):
    pass


def run(*command, ok=True):
    done = subprocess.run([str(c) for c in command], capture_output=True, text=True)
    if ok and done.returncode:
        raise Problem(f"{command[0]} ended with code {done.returncode}: {(done.stderr or done.stdout).strip()[-600:]}")
    return done.stdout + done.stderr


def require(condition, problem):
    if not condition:
        raise Problem(problem)


@contextlib.contextmanager
def mounted(image):
    with tempfile.TemporaryDirectory() as folder:
        run("hdiutil", "attach", "-nobrowse", "-readonly", "-mountpoint", folder, image)
        try:
            yield Path(folder)
        finally:
            run("hdiutil", "detach", "-quiet", "-force", folder)


def is_program(path):
    if path.is_symlink() or not path.is_file():
        return False
    with open(path, "rb") as file:
        return file.read(4) in (b"\xcf\xfa\xed\xfe", b"\xca\xfe\xba\xbe")


def check_app(app, version, identifier):
    contents = app / "Contents"
    info = plistlib.loads((contents / "Info.plist").read_bytes())
    for key, wanted in (("CFBundleShortVersionString", version), ("CFBundleIdentifier", identifier), ("LSMinimumSystemVersion", OLDEST),
                        ("CFBundleName", "Traçô"), ("CFBundleDisplayName", "Traçô")):
        require(info.get(key) == wanted, f"{key} is {info.get(key)!r}, expected {wanted!r}")
    run("codesign", "--verify", "--deep", "--strict", app)

    found = {str(path.relative_to(contents)): path for path in sorted(contents.rglob("*")) if is_program(path)}
    require(PROGRAMS <= set(found), f"missing: {', '.join(sorted(PROGRAMS - set(found)))}")
    teams = set()
    for name, path in found.items():
        run("codesign", "--verify", "--strict", path)
        signature = run("codesign", "-dvv", path)
        flags = re.search(r"flags=0x[0-9a-f]+\(([^)]*)\)", signature)
        require(flags and "runtime" in flags[1].split(","), f"{name} is not under the hardened runtime")
        teams.add(re.search(r"TeamIdentifier=(.*)", signature)[1])
        given = run("codesign", "-d", "--entitlements", "-", "--xml", path)
        given = plistlib.loads(given[given.index("<?xml"):given.index("</plist>") + 8].encode()) if "<?xml" in given else {}
        wanted = plistlib.loads((HERE / f"Config/{ENTITLEMENTS[name]}.entitlements").read_bytes()) if name in ENTITLEMENTS else {}
        require(given == wanted, f"{name} may do more or less than it should: {given}")
        commands = run("otool", "-l", path)
        oldest = re.findall(r"^\s+(?:minos|version) (\d+)\.(\d+)", "\n".join(re.findall(r"cmd LC_(?:BUILD_VERSION|VERSION_MIN_MACOSX)\n(?:.*\n){4}", commands)), re.M)
        require(oldest and all((int(a), int(b)) <= (15, 0) for a, b in oldest), f"{name} does not run on macOS {OLDEST}: {oldest}")
        require(run("lipo", "-archs", path).split() == [ARCH], f"{name} is not only for {ARCH}")
        for library in re.findall(r"^\t(\S+) \(comp", run("otool", "-L", path), re.M):
            require(library.startswith(("/usr/lib/", "/System/Library/", "@rpath/", "@loader_path/", "@executable_path/")), f"{name} needs {library}")
    # Neither the folders of who built it.
    for file in app.rglob("*"):
        if file.is_file() and not file.is_symlink():
            require(str(Path.home()).encode() not in file.read_bytes(), f"{file.name} has the path of a personal folder")
    require(len(teams) == 1, f"signed by more than one: {teams}")
    print(f"ok  the app: {len(found)} programs and libraries, {'ad hoc' if teams == {'not set'} else 'of ' + teams.copy().pop()}")

    licenses = contents / "Resources/Licenses"
    for name in ("LICENSE", "NOTICE"):
        require((licenses / name).is_file() and (licenses / name).read_bytes() == (ROOT / name).read_bytes(), f"{name} is not the one of this source")
    notices = (licenses / "third-party.txt").read_text()
    with open(HERE / "PDFCore/Cargo.lock", "rb") as file:
        hayro = next(p["version"] for p in tomllib.load(file)["package"] if p["name"] == "hayro")
    for text in (f"  hayro {hayro}\n", "\nlibarchive (", "\nliblzma, of XZ Utils (", "Foxit fonts", "CGATS ICC profile", "Adobe CMap"):
        require(text in notices, f"third-party.txt does not have {text.strip()!r}")
    require((contents / f"Resources/java/{ARCH}/legal/java.base/LICENSE").is_file(), "Java is without its license")
    print("ok  the notices")


def check_sources(path):
    fixed = dict(re.findall(r"^(JDK\w*)=(\S+)$", (HERE / "downloads.sh").read_text(), re.M))
    name = f"OpenJDK21U-jdk-sources_{fixed['JDK_VERSION']}.tar.gz"
    with tarfile.open(path) as bundle:
        files = {Path(member.name).name: member for member in bundle if member.isfile()}
        require(set(files) == {name, "prepare.sh", "downloads.sh", "Java.entitlements", "README.txt"}, f"{path.name} has {sorted(files)}")
        digest = hashlib.file_digest(bundle.extractfile(files[name]), "sha256").hexdigest()
        require(digest == fixed["JDK_SOURCES_SHA256"], f"{name} is not the expected one")
        for script in ("prepare.sh", "downloads.sh"):
            require(bundle.extractfile(files[script]).read() == (HERE / script).read_bytes(), f"{script} is not the one of this source")
    print("ok  the source code of Java")
    return fixed["JDK_VERSION"]


def check_java(app, version):
    release = (app / f"Contents/Resources/java/{ARCH}/release").read_text()
    require(version.split("_")[0] in release, f"the Java in the app is not {version}: {release}")


def check_notarized(image, app):
    for path in (image, app):
        run("xcrun", "stapler", "validate", path)
    run("spctl", "--assess", "--type", "execute", app)
    run("spctl", "--assess", "--type", "open", "--context", "context:primary-signature", image)
    print("ok  notarized")


def processes(folder, name):
    """Only the ones of this copy of the app."""
    commands = [line.split() for line in run("ps", "-axo", "pid=,command=").splitlines()]
    return [int(pid) for pid, program, *_ in commands if str(folder) in program and program.endswith(f"/{name}")]


def wait(what, find, seconds):
    end = time.monotonic() + seconds
    while time.monotonic() < end:
        if found := find():
            return found
        time.sleep(0.3)
    raise Problem(f"in {seconds} s, not seen: {what}")


def has_shown_page(pid):
    """The app says it in the log. The decoder runs also without a comic, to clean what was left."""
    return "first page shown" in run("log", "show", "--last", "2m", "--style", "compact", "--predicate",
                                     f'processID == {pid} AND category == "reader"')


def check_running(app, with_server):
    with tempfile.TemporaryDirectory() as folder:
        folder = Path(folder).resolve()
        installed = folder / "Applications/Traçô.app"
        installed.parent.mkdir()
        run("ditto", app, installed)
        comic = folder / "sample.cbz"
        samples.write_sample(comic)

        def find(name):
            return processes(folder, name)   # the accents of the app have two forms in Unicode
        try:
            run("open", "-n", "-a", installed, comic, "--args", "-section", "files")
            pid = wait("the app", lambda: find("Traco"), 30)[0]

            def without_java(seen):
                require(not find("java"), "a local file started Java")
                return seen()
            wait("the first page of the comic", lambda: without_java(lambda: has_shown_page(pid)), 60)
            end = time.monotonic() + 3
            while time.monotonic() < end:
                without_java(lambda: require(find("Traco") and find("Decoder"), "it ended by itself with the comic open"))
                time.sleep(0.1)
            print("ok  it opens a comic, without Java")
            stop(find)
            if with_server:
                run("open", "-n", "-a", installed, "--args", "-section", "library")
                java = wait("Java, after the download", lambda: find("java"), 600)
                wait("the server", lambda: "LISTEN" in run("lsof", "-a", "-nP", "-iTCP", "-sTCP:LISTEN", "-p", java[0], ok=False), 180)
                stop(find)
                wait("the end of Java, after the one of the app", lambda: not find("java"), 20)
                print("ok  it starts the server, and Java ends with the app")
        finally:
            stop(find)


def stop(find):
    for pid in find("Traco"):
        run("kill", pid, ok=False)
    wait("the end of the app", lambda: not find("Traco"), 20)


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("folder", type=Path)
    parser.add_argument("--notarized", action="store_true")
    parser.add_argument("--run", action="store_true")
    parser.add_argument("--server", action="store_true")
    parser.add_argument("--identifier", default="io.github.iandark.Traco")
    args = parser.parse_args()
    with open(ROOT / "linux/Cargo.toml", "rb") as file:
        version = tomllib.load(file)["package"]["version"]
    image = args.folder / f"traco-v{version}-macos-{ARCH}.dmg"
    try:
        java = check_sources(args.folder / f"traco-v{version}-macos-sources.tar")
        with mounted(image) as folder:
            shown = {path.name for path in folder.iterdir() if not path.name.startswith(".")}
            require(shown == {"Traçô.app", "Applications"} and (folder / "Applications").readlink() == Path("/Applications"), f"the image has {shown}")
            app = folder / "Traçô.app"
            check_app(app, version, args.identifier)
            check_java(app, java)
            if args.notarized:
                check_notarized(image, app)
            if args.run or args.server:
                check_running(app, args.server)
    except (Problem, OSError) as problem:
        sys.exit(f"{image.name}: {problem}")


if __name__ == "__main__":
    main()
