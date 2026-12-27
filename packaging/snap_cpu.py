#!/usr/bin/env python3
"""Checks that the Snap runs on any x86-64 processor, not only on those with AVX2 (x86-64-v3).

Ubuntu 26.04 has two sets of packages with the same names and versions: "amd64", for every
processor, and "amd64v3". The images of the public clouds, GitHub's included, only have the
second, whose GCC also compiles for it by default. What is built there says "amd64" all the same,
and only fails on the computer of whoever has an older processor.

  inspect FOLDER   the programs and libraries of an unpacked Snap, without running them
  emulate FOLDER   runs the app, its PDF helper and Java on emulated processors; as root, on a
                   disposable Ubuntu 26.04 system with the packages that "tools" prints

An instruction that not every processor has is not a defect by itself: a program may choose it
after asking the processor. DISPATCHED has the files that do, and only running them tells whether
they choose well. In any other file, one is enough to refuse. The Snap uses the libraries of other
Snaps, GNOME's and core26, whose requirements are shown apart: they are not of this package.

Complements the test of the installed Snap in packaging/release-test; does not replace it: here
there is no snapd and no confinement. Needs Python 3.11+, and binutils to inspect.
"""

import argparse
import contextlib
import os
import re
import shutil
import signal
import socket
import struct
import subprocess
import sys
import tempfile
import threading
import time
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE / "release-test"))
import release_test  # noqa: E402  the sample files, and what each page of the PDF looks like

TOOLS = "binutils curl dbus-daemon python3-yaml qemu-user squashfs-tools xdotool xvfb"

# Files with instructions that not every processor has, chosen when they run.
DISPATCHED = {
    "usr/bin/traco": "Rust crates that ask the processor (memchr, ring's assembly and others)",
    "jre/lib/libjsvml.so": "Java's vector mathematics, which the JVM only calls where there is AVX",
}

# The oldest first. "baseline" is what every x86-64 processor has, up to SSE2.
PROCESSORS = {
    "baseline": "qemu64,-sse3,-ssse3,-sse4.1,-sse4.2,-sse4a,-popcnt,-cx16,-lahf-lm,-abm",
    "Nehalem": "Nehalem", "SandyBridge": "SandyBridge", "Haswell": "Haswell",
}

ISA = {1: "x86-64-baseline", 2: "x86-64-v2", 4: "x86-64-v3", 8: "x86-64-v4"}
# From SSE3 on, as objdump writes them: with a "v" before, everything that came with AVX. Not TZCNT, which
# GCC writes for any processor: an older one reads it as BSF, with the same result except for zero, and GCC
# only does it where zero cannot be. LZCNT, read as BSR, gives another result.
NEWER = re.compile(
    r"\t(?:v[a-z][a-z0-9]+|k(?:mov|and|or|xor|not|test|shift|unpck|add)[a-z]*|andn|bextr|bls(?:i|r|msk)|bzhi|mulx|pdep|pext"
    r"|rorx|sarx|shlx|shrx|lzcnt|popcnt|movbe|adcx|adox|crc32[bwlq]?|cmpxchg16b|lddqu|addsubp[sd]|h(?:add|sub)p[sd]"
    r"|movddup|movs[hl]dup|fisttp[a-z]*|pshufb|palignr|pabs[bwd]|ph(?:add|sub)s?[wd]|pmaddubsw|pmulhrsw|psign[bwd]"
    r"|p?blend[a-z]*|dpp[sd]|extractps|insertps|movntdqa|mpsadbw|packusdw|pcmp(?:eqq|gtq|[ei]str[im])|p(?:ext|ins)r[bdq]"
    r"|phminposuw|pm(?:ax|in)(?:s[bd]|u[wd])|pmov[sz]x[a-z]+|pmul(?:dq|ld)|ptest|round[ps][sd]|aes[a-z0-9]+|pclmul[a-z]+"
    r"|sha(?:1|256)[a-z0-9]+)(?:\s|$)", re.MULTILINE)
# These also begin with a "v", but are as old as protected mode.
OLDER = re.compile(r"\t(?:verr|verw)(?:\s|$)", re.MULTILINE)


class Problem(Exception):
    """The Snap does not run on every x86-64 processor, or that could not be proved."""


# --- Inspection ---------------------------------------------------------------


def elf_files(folder):
    """Path inside the folder of every x86-64 ELF file, whatever its name and permissions."""
    found = []
    for path in sorted(folder.rglob("*")):
        if path.is_symlink() or not path.is_file():
            continue
        with open(path, "rb") as file:
            head = file.read(20)
        if head[:4] == b"\x7fELF":
            if head[4:6] != b"\x02\x01" or head[18:20] != b"\x3e\0":
                raise Problem(f"{path.relative_to(folder)} is not for x86-64")
            found.append(str(path.relative_to(folder)))
    return found


def required_isa(data):
    """What the file itself says that the processor must have (GNU_PROPERTY_X86_ISA_1_NEEDED): the
    system's loader refuses to open it on a lesser one. Most libraries say nothing."""
    needed, (offset, size, count) = 0, (*struct.unpack_from("<Q", data, 32), *struct.unpack_from("<HH", data, 54))
    for i in range(count):
        kind, _, start, _, _, length = struct.unpack_from("<IIQQQQ", data, offset + i * size)
        if kind != 0x6474e553:   # PT_GNU_PROPERTY
            continue
        at, end = start + 16, start + length   # after the header of the note and its name, "GNU"
        while at + 8 <= end:
            what, long = struct.unpack_from("<II", data, at)
            if what == 0xc0008002:
                needed |= struct.unpack_from("<I", data, at + 8)[0]
            at += 8 + (long + 7) // 8 * 8
    return [name for bit, name in ISA.items() if needed & bit]


def newer_instructions(path):
    """How many instructions the file has that not every x86-64 processor knows."""
    done = subprocess.Popen(["objdump", "--disassemble", "--no-show-raw-insn", str(path)], stdout=subprocess.PIPE,
                            stderr=subprocess.DEVNULL, text=True, env={**os.environ, "LC_ALL": "C"})
    count = lines = 0
    while text := "".join(done.stdout.readlines(1 << 22)):
        lines += text.count("\n")
        count += len(NEWER.findall(text)) - len(OLDER.findall(text))
    if done.wait() or not lines:
        raise Problem(f"objdump could not read {path}")
    return count


def inspect(folder):
    """One (file, what it says it needs, instructions beyond the baseline) for each program and library."""
    files = elf_files(folder)
    if absent := {"usr/bin/traco", "jre/bin/java", "jre/lib/server/libjvm.so"} - set(files):
        raise Problem(f"Not an unpacked Snap of Traçô; missing: {', '.join(sorted(absent))}")
    with ThreadPoolExecutor(os.cpu_count()) as pool:
        counts = list(pool.map(lambda name: newer_instructions(folder / name), files))
    return [(name, required_isa((folder / name).read_bytes()), count) for name, count in zip(files, counts)]


def refused(found):
    """Why each file could not be in the Snap."""
    problems = []
    for name, isa, count in found:
        if beyond := [level for level in isa if level != ISA[1]]:
            problems.append(f"{name} says that it needs {', '.join(beyond)}")
        elif count and name not in DISPATCHED:
            problems.append(f"{name} has {count} instructions that not every x86-64 processor knows")
    return problems


def command_inspect(args):
    found = inspect(args.folder)
    problems = refused(found)
    print(f"{len(found)} programs and libraries; with instructions beyond the baseline:")
    for name, _, count in found:
        if count:
            print(f"  {name}: {count}" + (f" (chosen when it runs: {DISPATCHED[name]})" if name in DISPATCHED else ""))
    if problems:
        shown = "\n  ".join(problems[:20] + ([f"and {len(problems) - 20} more"] if len(problems) > 20 else []))
        raise Problem(f"{len(problems)} files need more than x86-64-baseline:\n  {shown}")


# --- Emulation ----------------------------------------------------------------


USER, HOME, WIDTH, HEIGHT = 1000, "/home/tester", 1000, 700
HELPER_LIMIT = 1024   # MiB
NAME = "traco-manga"   # of the Snap and of its command: "traco" is the program inside
QEMU = "/run/emulator"   # inside the root of the Snap: the emulator and what replaces the programs


def run(*command, **options):
    done = subprocess.run([str(c) for c in command], capture_output=True, text=True, **options)
    if done.returncode:
        raise Problem(f"{command[0]} failed: {done.stderr.strip() or done.stdout.strip()}")
    return done.stdout


class Hello(threading.Thread):
    """Stands for github.com: keeps the beginning of what the app sends to open a TLS connection.
    It only gets there after creating its keys, with code compiled from C (ring)."""

    def __init__(self):
        super().__init__(daemon=True)
        self.data = b""
        self.listener = socket.create_server(("127.0.0.1", 443))

    def run(self):
        with contextlib.suppress(OSError):
            while True:
                connection, _ = self.listener.accept()
                with connection:
                    connection.settimeout(60)
                    self.data = self.data or connection.recv(4096)

    @property
    def received(self):
        return self.data[:2] == b"\x16\x03" and self.data[5:6] == b"\x01"   # a handshake record, ClientHello


class Machine:
    """The Snap as snapd would show it to its programs, but running them on an emulated processor."""

    def __init__(self, folder, platform, processor):
        self.folder, self.platform, self.processor = folder.resolve(), platform, PROCESSORS[processor]
        self.mounted, self.processes = [], []
        self.scratch = Path(tempfile.mkdtemp(prefix="snap-cpu-"))
        self.root, self.shared = self.scratch / "root", self.scratch / "shared"
        self.log = self.scratch / "app.log"

    def __enter__(self):
        try:
            self.prepare()
        except BaseException:
            self.__exit__()
            raise
        return self

    def __exit__(self, *_):
        self.stop()
        for process in reversed(self.processes):
            process.terminate()
            process.wait()
        for target in reversed(self.mounted):
            subprocess.run(["umount", "--lazy", str(target)], check=False)
        if not any(str(self.root) in line for line in Path("/proc/self/mounts").read_text().splitlines()):
            shutil.rmtree(self.scratch, ignore_errors=True)   # never through a mount that is still there

    def mount(self, source, inside, *options):
        target = self.root / inside.lstrip("/")
        run("mount", *options, source, target)
        self.mounted.append(target)
        return target

    def prepare(self):
        import yaml
        self.root.mkdir()
        self.shared.mkdir()
        self.mount(self.platform / "core26/current", "/", "--bind")
        self.mount("/proc", "/proc", "--rbind")
        self.mount("/dev", "/dev", "--rbind")
        for inside in ("/tmp", "/run", "/home", "/snap"):
            self.mount("tmpfs", inside, "-t", "tmpfs", "-o", "mode=755")
        os.chmod(self.root / "tmp", 0o1777)
        self.snap = f"/snap/{NAME}/x1"
        for inside in (self.snap, f"/snap/{NAME}/original", QEMU, HOME, "/run/user/1000", "/tmp/.X11-unix"):
            (self.root / inside.lstrip("/")).mkdir(parents=True)
        os.chown(self.root / "run/user/1000", USER, USER)
        for inside in (self.snap, f"/snap/{NAME}/original"):
            self.mount(self.folder, inside, "--bind")
        for name, inside in (("gnome-core26", "gnome-platform"), ("mesa-2604", "gpu-2604")):
            self.mount(self.platform / name / "current", f"{self.snap}/{inside}", "--bind")
        shutil.copy(shutil.which("qemu-x86_64"), self.root / QEMU.lstrip("/"))
        # The programs that the app starts would run on the real processor.
        # The app starts itself again as its PDF helper, which refuses to work without a memory limit, and the
        # emulator ignores the limits that a program asks for: this one, below what it asks, is real.
        for name, program, limit in (("java", "jre/bin/java", ""), ("traco", "usr/bin/traco", f"ulimit -v {HELPER_LIMIT << 10}\n")):
            wrapper = self.root / QEMU.lstrip("/") / name
            wrapper.write_text(f"#!/bin/sh\n{limit}exec {self.emulator()} /snap/{NAME}/original/{program} \"$@\"\n")
            wrapper.chmod(0o755)
        self.replace("java", "jre/bin/java")
        # The launcher of the GNOME extension asks snapd whether the other Snaps are connected.
        services = self.root / "run/services"
        services.mkdir()
        (services / "snapctl").write_text('#!/bin/sh\n[ "$1" = is-connected ]\n')
        (services / "snapctl").chmod(0o755)
        for name, text in (("hosts", "127.0.0.1 localhost github.com\n"),
                           ("passwd", f"root:x:0:0::/root:/bin/sh\ntester:x:{USER}:{USER}::{HOME}:/bin/sh\n")):
            (self.shared / name).write_text(text)
            self.mount(self.shared / name, f"/etc/{name}", "--bind")
        comics = self.root / HOME.lstrip("/") / "Comics"
        comics.mkdir()
        release_test.write_sample(comics / "sample.cbz")
        self.environment = self.snap_environment(yaml.safe_load((self.folder / "meta/snap.yaml").read_text()))
        for path in (comics.parent, *comics.parent.rglob("*")):
            os.chown(path, USER, USER)
        self.start_services()

    def emulator(self):
        return f"{QEMU}/qemu-x86_64 -tb-size 128 -cpu {self.processor}"

    def replace(self, name, program):
        self.mount(self.root / QEMU.lstrip("/") / name, f"{self.snap}/{program}", "--bind")

    def snap_environment(self, metadata):
        """What snapd and the Snap itself define, read from the Snap."""
        app = metadata["apps"][NAME]
        self.chain = [f"{self.snap}/{program}" for program in app["command-chain"]]
        environment = {
            "SNAP": self.snap, "SNAP_NAME": NAME, "SNAP_INSTANCE_NAME": NAME, "SNAP_REVISION": "x1", "SNAP_ARCH": "amd64",
            "SNAP_VERSION": str(metadata["version"]), "SNAP_REAL_HOME": HOME, "SNAP_USER_DATA": f"{HOME}/snap/{NAME}/x1",
            "SNAP_USER_COMMON": f"{HOME}/snap/{NAME}/common", "SNAP_DATA": "/tmp/data", "SNAP_COMMON": "/tmp/common",
            "SNAP_LIBRARY_PATH": "/var/lib/snapd/lib/gl", "HOME": f"{HOME}/snap/{NAME}/x1", "USER": "tester", "LANG": "C.UTF-8",
            "PATH": "/run/services:/usr/sbin:/usr/bin:/sbin:/bin", "XDG_RUNTIME_DIR": "/run/user/1000", "DISPLAY": ":97", "GDK_BACKEND": "x11",
            "GTK_A11Y": "none", "GSK_RENDERER": "cairo", "DBUS_SESSION_BUS_ADDRESS": "unix:path=/run/user/1000/bus"}
        for name in ("SNAP_USER_DATA", "SNAP_USER_COMMON"):
            (self.root / environment[name].lstrip("/")).mkdir(parents=True)
        for name, value in {**metadata.get("environment", {}), **app.get("environment", {})}.items():
            environment[name] = run("sh", "-c", f'printf %s "{value}"', env=environment)
        return environment

    def start_services(self):
        """A screen and a session bus, both of this system and on the real processor."""
        frames = self.scratch / "frames"
        frames.mkdir()
        self.processes.append(subprocess.Popen(["Xvfb", ":97", "-screen", "0", f"{WIDTH}x{HEIGHT}x24", "-fbdir", str(frames),
                                                "-nolisten", "tcp", "-noreset", "-ac"], stderr=subprocess.DEVNULL))
        self.screen = frames / "Xvfb_screen0"
        self.until(lambda: Path("/tmp/.X11-unix/X97").exists() and self.screen.exists(), 20, "Xvfb did not start")
        self.mount("/tmp/.X11-unix", "/tmp/.X11-unix", "--bind")
        self.processes.append(subprocess.Popen(
            ["setpriv", f"--reuid={USER}", f"--regid={USER}", "--clear-groups", "dbus-daemon", "--session", "--nofork",
             f"--address=unix:path={self.root}/run/user/1000/bus"], stderr=subprocess.DEVNULL))

    def until(self, condition, seconds, problem, process=None, every=0.3):
        limit = time.monotonic() + seconds
        while not (value := condition()):
            if process and process.poll() is not None:
                raise Problem(f"{problem}: it ended with code {process.returncode}: {self.last_words()}")
            if time.monotonic() > limit:
                raise Problem(f"{problem} within {seconds} s: {self.last_words()}")
            time.sleep(every)
        return value

    def last_words(self):
        lines = self.log.read_text(errors="replace").splitlines() if self.log.is_file() else []
        telling = [line for line in lines if re.search(r"target signal|ISA level|Illegal|panicked", line)]
        return " / ".join((telling or lines)[-3:]) or "it said nothing"

    def start(self, *command):
        self.output = open(self.log, "ab")
        self.app = subprocess.Popen(["chroot", f"--userspec={USER}:{USER}", str(self.root), *command], env=self.environment,
                                    stdin=subprocess.DEVNULL, stdout=self.output, stderr=self.output, start_new_session=True)
        return self.app

    def stop(self):
        """Every program of the emulator, whoever started it."""
        for pid in self.emulated(""):
            with contextlib.suppress(OSError):
                os.kill(pid, signal.SIGKILL)
        if getattr(self, "app", None):
            self.app.wait()

    def emulated(self, text):
        """Processes of the emulator here with this text in the command."""
        found = []
        for path in Path("/proc").glob("[0-9]*/cmdline"):
            with contextlib.suppress(OSError):
                command = path.read_bytes().replace(b"\0", b" ").decode(errors="replace")
                if command.startswith(f"{QEMU}/") and text in command:
                    found.append(int(path.parent.name))
        return found

    def shows(self, color):
        """A tenth of the screen has that color, give or take 10 in each channel."""
        data = self.screen.read_bytes()[-WIDTH * HEIGHT * 4:]
        want = tuple(int(color[i:i + 2], 16) for i in (4, 2, 0))
        sample = range(0, len(data), 4 * 7)
        near = sum(all(abs(data[at + i] - want[i]) <= 10 for i in range(3)) for at in sample)
        return near > len(sample) // 10

    # What is proved on each processor.

    def java(self):
        done = self.start(f"{self.snap}/jre/bin/java", "-version")
        try:
            done.wait(180)
        except subprocess.TimeoutExpired:
            raise Problem("Java did not end") from None
        text = self.log.read_text(errors="replace")
        if done.returncode or "OpenJDK" not in text:
            raise Problem(f"Java ended with code {done.returncode}: {self.last_words()}")
        return next(line for line in text.splitlines() if "Runtime Environment" in line).strip()

    def open_app(self, *arguments):
        """The way snapd does, with the programs that prepare the environment before."""
        program = f"{self.snap}/usr/bin/traco"
        app = self.start(*self.chain, *self.emulator().split(), program, *arguments)

        def loaded():
            for pid in self.emulated(program):
                with contextlib.suppress(FileNotFoundError, ProcessLookupError):
                    if program in Path(f"/proc/{pid}/maps").read_text():
                        return True
            return False
        # The app starts its PDF helper by its own path, which has to lead to the emulator, but only once the
        # emulator has read the app from there; "pages" checks that it was in time.
        self.until(loaded, 120, "The app did not start", app, every=0.02)
        self.replace("traco", "usr/bin/traco")
        return app

    def window(self):
        found = subprocess.run(["xdotool", "search", "--onlyvisible", "--name", "Traçô"], capture_output=True, text=True,
                               env={**os.environ, "DISPLAY": ":97"})
        return found.stdout.split()[0] if found.stdout.split() else None

    def key(self, name):
        run("xdotool", "windowfocus", self.window(), "key", "--clearmodifiers", name, env={**os.environ, "DISPLAY": ":97"})

    def pages(self, hello):
        """The app draws the PDF with its helper, and gets to open a TLS connection to download the server."""
        app = self.open_app(f"{HOME}/Comics/sample.pdf")
        pages = [page for page in release_test.PDF_PAGES if not page[1].startswith("!")][:5]
        for number, (name, color) in enumerate(pages):
            if number:
                self.key("Next")
            self.until(lambda: self.shows(color), 120, f"The PDF page '{name}' did not appear", app)
        limits = set(re.findall(r"PDF helper started, address space limited to (\d+) MiB", self.log.read_text(errors="replace")))
        if limits != {str(HELPER_LIMIT)}:   # outside the emulator, it would have another one
            raise Problem(f"The PDF helper did not run in the emulator, so nothing was proved about it: {limits or 'not seen'}")
        self.key("Escape")   # reading a local file starts no server: the library, behind it, does
        self.until(lambda: hello.received, 60, "The app did not begin the TLS connection of the server's download", app)
        return f"PDF pages {', '.join(name for name, _ in pages)}; TLS keys created"

    def server(self, jar):
        """The real server, started by the app, answers."""
        folder = self.root / f"{HOME}/snap/{NAME}/common/.local/share/traco/server".lstrip("/")
        folder.mkdir(parents=True)
        shutil.copy(jar, folder / "Suwayomi-Server.jar")
        for path in (*list(folder.parents)[:4], folder, folder / "Suwayomi-Server.jar"):
            os.chown(path, USER, USER)
        app = self.open_app()
        began = time.monotonic()

        def answer():
            done = subprocess.run(["curl", "--silent", "--max-time", "20", "--header", "Content-Type: application/json", "--data",
                                   '{"query": "{ aboutServer { version } }"}', "http://127.0.0.1:4567/api/graphql"],
                                  capture_output=True, text=True)
            return re.search(r'"version":"([^"]+)"', done.stdout)
        found = self.until(answer, 900, "The server did not answer", app)
        return f"Suwayomi-Server {found[1]} answered after {time.monotonic() - began:.0f} s"


def command_emulate(args):
    if os.geteuid():
        raise Problem("Needs root, on a disposable system")
    if missing := [name for name in ("qemu-x86_64", "Xvfb", "xdotool", "dbus-daemon") if not shutil.which(name)]:
        raise Problem(f"Not installed: {', '.join(missing)}. On Ubuntu 26.04: apt-get install {TOOLS}")
    # The mounts below stay in this process and the ones it starts.
    os.unshare(os.CLONE_NEWNS)
    run("mount", "--make-rprivate", "/")
    hello = Hello()
    hello.start()
    problems = []
    for name in args.processor or PROCESSORS:
        steps = [("Java", lambda machine: machine.java()), ("app", lambda machine: machine.pages(hello))]
        if args.server:
            steps.append(("server", lambda machine: machine.server(args.server)))
        for step, prove in steps:
            hello.data, began = b"", time.monotonic()
            try:
                with Machine(args.folder, args.platform, name) as machine:
                    message = prove(machine)
            except Problem as exc:
                problems.append(f"{name}, {step}: {exc}")
                message = f"FAILED: {exc}"
            print(f"{name}, {step}: {message} ({time.monotonic() - began:.0f} s)", flush=True)
    if problems:
        raise Problem("It does not run on every processor:\n  " + "\n  ".join(problems))


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    commands = parser.add_subparsers(dest="command", required=True)
    look = commands.add_parser("inspect")
    look.add_argument("folder", type=Path)
    look.set_defaults(function=command_inspect)
    emulate = commands.add_parser("emulate")
    emulate.add_argument("folder", type=Path)
    emulate.add_argument("--platform", type=Path, default=Path("/snap"), help="where core26, gnome-core26 and mesa-2604 are")
    emulate.add_argument("--processor", action="append", choices=PROCESSORS, help="default: all of them")
    emulate.add_argument("--server", type=Path, metavar="JAR", help="also start this Suwayomi-Server")
    emulate.set_defaults(function=command_emulate)
    commands.add_parser("tools", help="the packages that these commands need").set_defaults(text=TOOLS)
    commands.add_parser("processors", help="the ones of emulate").set_defaults(text=" ".join(PROCESSORS))
    args = parser.parse_args(argv)
    if "text" in args:
        print(args.text)
        return 0
    try:
        args.function(args)
    except Problem as exc:
        print(f"Error: {exc}", file=sys.stderr)
        return 1
    print(f"{args.command}: ok")
    return 0


if __name__ == "__main__":
    sys.exit(main())
