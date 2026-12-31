#!/usr/bin/env python3
"""End-to-end test of Traçô through its interface, in the manner of Selenium.

Starts a clean Suwayomi-Server with manga of its local source, opens Traçô in
Xvfb on a private D-Bus session with the accessibility bus, and goes through
every section the way a person would: it finds widgets by role and name
(AT-SPI), presses them, types and reads the screen back, and checks what the
server stored. Nothing of the user's is used or touched: HOME, XDG folders,
port and display are all its own, and it stops only what it started.

    python3 linux/tests/e2e/run.py --jar Suwayomi-Server.jar [--bin linux/target/release/traco]

Needs: Xvfb, xdotool, ImageMagick (import), dbus-daemon, at-spi2-core,
python-gobject and Java 21. The online sources, extensions and trackers are
not exercised: they need the network and accounts.
"""

import argparse
import contextlib
import itertools
import json
import os
import re
import select
import shutil
import signal
import socket
import subprocess
import sys
import tarfile
import tempfile
import time
import traceback
import urllib.request
import zipfile
from pathlib import Path

from gi.repository import Gio, GLib

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[2]
sys.path.insert(0, str(HERE))
sys.path.insert(0, str(ROOT / "packaging" / "release-test"))

import proxy  # noqa: E402
import release_test as samples  # noqa: E402  (images, PDFs and comics)
import ui  # noqa: E402

APP_ID = "io.github.iandark.Traco"
SERVER_START = 180
DISPLAY_START = 10
MANAGED_PORT = 4567  # where the app starts its own server: fixed in linux/src/server.rs
HOLD_LIMIT = 60  # s a server is held back (see held_servers); less than the app waits for one to start
PAGE = re.compile(r"^(\d+)(?:–\d+)? / (\d+)$")  # "13 / 20", or a pair in double page: "17–18 / 20"

# The local manga: name -> pages of each chapter, in order; each page's size when it is not
# the usual one. Gamma's are for the webtoon: pages that all fit on the screen, two of them
# at a time, and short ones between tall ones.
MANGA = {
    "Alpha": [1, 20, 5],
    "Beta": [3],
    "Gamma": [[(900, 100)] * 4, [(900, 500)] * 8, [(300, 900), (900, 200)] * 6],
}


# --- Environment -------------------------------------------------------------


def free_port():
    with socket.socket() as s:
        s.bind(("127.0.0.1", 0))
        return s.getsockname()[1]


def display_number(fd, limit):
    """The display Xvfb writes to `fd` once it is ready, a number and a line break. Waits at
    most `limit` seconds for the whole of it, whatever part of it comes before."""
    end = time.monotonic() + limit
    said = b""
    while not said.endswith(b"\n"):
        left = end - time.monotonic()
        if left <= 0 or not select.select([fd], [], [], left)[0]:
            raise RuntimeError(f"Xvfb did not say its display in {limit:g} s (got {said!r}); see xvfb.log")
        part = os.read(fd, 64)
        if not part:
            raise RuntimeError(f"Xvfb ended without saying its display (got {said!r}); see xvfb.log")
        said += part
    if not said.strip().isdigit():
        raise RuntimeError(f"Xvfb said {said!r} instead of its display; see xvfb.log")
    return int(said)


def colors(n):
    palette = [(220, 40, 40), (40, 160, 60), (40, 80, 220), (220, 180, 30), (160, 40, 200)]
    return palette[n % len(palette)]


def comic(path, pages, offset=0):
    sizes = [(300, 450)] * pages if isinstance(pages, int) else pages
    with zipfile.ZipFile(path, "w") as z:
        for i, (width, height) in enumerate(sizes):
            rgb = bytes(colors(i + offset)) * (width * height)
            z.writestr(f"{i + 1:03}.png", samples.write_png(width, height, rgb))


class Env:
    """Folders, server, display, buses and the app, all owned by this run."""

    def __init__(self, args):
        self.args = args
        self.work = Path(tempfile.mkdtemp(prefix="traco-e2e-"))
        self.out = Path(args.output).resolve()
        self.out.mkdir(parents=True, exist_ok=True)
        self.home = self.work / "home"
        self.config = self.home / ".config/traco/config.json"
        # A Snap only runs in the user's own session, with its own folders: see snap.sh.
        self.snap = args.bin.startswith("/snap/bin/")
        if self.snap:
            self.config = Path.home() / "snap/traco-manga/current/.config/traco/config.json"
        self.server_root = self.work / "server"
        self.files = self.work / "files"
        self.data = self.home / ".local/share/traco"
        self.java = self.work / "java"  # see record_java
        for d in (self.home, self.server_root / "local", self.files):
            d.mkdir(parents=True)
        self.port = free_port()
        self.url = f"http://127.0.0.1:{self.port}"
        self.display = None  # chosen by Xvfb
        self.procs = {}
        self.app = None
        self.bus = None

    # -- processes owned by the run ----------------------------------------

    def spawn(self, key, cmd, log, env=None, pass_fds=()):
        with open(self.out / log, "ab") as handle:
            proc = subprocess.Popen(cmd, stdout=handle, stderr=subprocess.STDOUT, env=env, cwd=self.work,
                                    start_new_session=True, pass_fds=pass_fds)
        self.procs[key] = proc
        return proc

    def stop(self, key, timeout=20):
        proc = self.procs.pop(key, None)
        if proc is None or proc.poll() is not None:
            return None
        proc.terminate()
        try:
            return proc.wait(timeout)
        except subprocess.TimeoutExpired:
            proc.kill()
            return proc.wait()

    def close(self):
        for key in ["app", "registry", "launcher", "server", "xvfb"]:
            self.stop(key)
        if self.bus:
            try:
                os.kill(self.bus, signal.SIGTERM)
            except ProcessLookupError:
                pass
        if not self.args.keep:
            shutil.rmtree(self.work, ignore_errors=True)

    # -- fixtures -------------------------------------------------------------

    def write_fixtures(self):
        for name, chapters in MANGA.items():
            folder = self.server_root / "local" / name
            folder.mkdir()
            for i, pages in enumerate(chapters, 1):
                comic(folder / f"Chapter {i}.cbz", pages, offset=i)
        samples.write_sample(self.files / "sample.cbz")
        (self.files / "simple.pdf").write_bytes(
            samples.write_pdf([samples.pdf_page("vector"), samples.pdf_page("after-errors")])
        )
        folder = self.files / "images"
        folder.mkdir()
        for i in (1, 2, 10):  # natural order: 1, 2, 10
            (folder / f"{i}.png").write_bytes(samples.write_png(200, 300, bytes(colors(i)) * (200 * 300)))

    # -- server ---------------------------------------------------------------

    def start_server(self):
        props = {
            "rootDir": self.server_root,
            "ip": "127.0.0.1",
            "port": self.port,
            "webUIEnabled": "false",
            "initialOpenInBrowserEnabled": "false",
            "systemTrayEnabled": "false",
            "kcefEnabled": "false",
        }
        cmd = ["java", "-XX:+UseSerialGC", "-Xmx512m"]
        cmd += [f"-Dsuwayomi.tachidesk.config.server.{k}={v}" for k, v in props.items()]
        cmd += ["-jar", str(Path(self.args.jar).resolve())]
        self.spawn("server", cmd, "server.log", env={**os.environ, "HOME": str(self.home)})
        ui.wait(self.server_up, SERVER_START, "Suwayomi-Server to answer")

    def server_up(self):
        try:
            return "version" in json.dumps(self.gql("{ aboutServer { version } }"))
        except Exception:
            return False

    def stop_server(self):
        self.stop("server", timeout=60)

    @contextlib.contextmanager
    def paused(self, key):
        """The process stops meanwhile: a server does not answer, with its connections
        open; the app handles later, at once, what it was sent."""
        pid = self.procs[key].pid
        os.kill(pid, signal.SIGSTOP)
        try:
            yield
        finally:
            os.kill(pid, signal.SIGCONT)

    def gql(self, query, variables=None):
        body = json.dumps({"query": query, "variables": variables or {}}).encode()
        req = urllib.request.Request(
            f"{self.url}/api/graphql", body, {"Content-Type": "application/json"}
        )
        with urllib.request.urlopen(req, timeout=60) as resp:
            answer = json.load(resp)
        if answer.get("errors"):
            raise RuntimeError(f"GraphQL error: {answer['errors']}")
        return answer["data"]

    def seed_library(self):
        """Lists the local source, puts every manga in the library and loads its chapters."""
        mangas = self.gql(
            'mutation { fetchSourceManga(input: {source: "0", type: POPULAR, page: 1}) { mangas { id title } } }'
        )["fetchSourceManga"]["mangas"]
        self.manga = {m["title"]: m["id"] for m in mangas}
        self.chapters = {}
        for title, mid in self.manga.items():
            self.gql("mutation($id: Int!) { updateManga(input: {id: $id, patch: {inLibrary: true}}) { manga { id } } }", {"id": mid})
            self.refresh_chapters(title)
        self.seeded = time.monotonic()

    def refresh_chapters(self, title):
        got = self.gql(
            "mutation($id: Int!) { fetchChapters(input: {mangaId: $id}) { chapters { id name } } }",
            {"id": self.manga[title]},
        )["fetchChapters"]["chapters"]
        self.chapters[title] = {c["name"]: c["id"] for c in got}

    def chapter(self, title, name):
        cid = self.chapters[title][name]
        c = self.gql("query($id: Int!) { chapter(id: $id) { lastPageRead isRead } }", {"id": cid})["chapter"]
        return c["lastPageRead"], c["isRead"]

    def set_chapter(self, title, name, page, read):
        """As the reader would leave it: the server keeps a page only once it knows how many
        the chapter has (before the first fetch of its pages, lastPageRead stays 0)."""
        self.gql("mutation($id: Int!) { fetchChapterPages(input: {chapterId: $id}) { pages } }",
                 {"id": self.chapters[title][name]})
        self.gql(
            "mutation($id: Int!, $p: Int!, $r: Boolean!) { updateChapter(input: {id: $id, patch: {lastPageRead: $p, isRead: $r}}) { chapter { id } } }",
            {"id": self.chapters[title][name], "p": page, "r": read},
        )

    # -- display, buses and app -------------------------------------------------

    def start_display(self):
        # Xvfb takes a free display and says which: runs side by side do not collide.
        ours, theirs = os.pipe()
        try:
            try:
                self.spawn("xvfb", ["Xvfb", "-displayfd", str(theirs), "-screen", "0", "1280x800x24", "-nolisten", "tcp"],
                           "xvfb.log", pass_fds=(theirs,))
            finally:
                os.close(theirs)
            self.display = f":{display_number(ours, DISPLAY_START)}"
        except BaseException:
            self.stop("xvfb")
            raise
        finally:
            os.close(ours)
        if self.snap:
            return  # the user's bus, which starts the accessibility one when asked for it
        out = subprocess.check_output(["dbus-daemon", "--session", "--fork", "--print-address=1", "--print-pid=1"], text=True)
        address, pid = out.split()[:2]
        self.bus = int(pid)
        os.environ["DBUS_SESSION_BUS_ADDRESS"] = address  # for this process's AT-SPI client
        base = self.base_env()
        self.spawn("launcher", ["/usr/lib/at-spi-bus-launcher", "--launch-immediately"], "atspi.log", env=base)
        time.sleep(1)
        self.spawn("registry", ["/usr/lib/at-spi2-registryd", "--use-gnome-session=false"], "atspi.log", env=base)
        time.sleep(1)

    def base_env(self):
        if self.snap:
            return {**os.environ, "DISPLAY": self.display, "GDK_BACKEND": "x11", "GDK_DEBUG": "no-portals", "LANG": "C.UTF-8"}
        return {
            "PATH": os.environ.get("PATH", "/usr/bin:/bin"),
            "HOME": str(self.home),
            "DISPLAY": self.display,
            "DBUS_SESSION_BUS_ADDRESS": os.environ["DBUS_SESSION_BUS_ADDRESS"],
            "XDG_CONFIG_HOME": str(self.home / ".config"),
            "XDG_DATA_HOME": str(self.home / ".local/share"),
            "XDG_CACHE_HOME": str(self.home / ".cache"),
            "XDG_RUNTIME_DIR": str(self.work / "runtime"),
            "GDK_BACKEND": "x11",
            "GDK_DEBUG": "no-portals",  # file dialogs in the app's own accessibility tree
            "LANGUAGE": "en",
            "LANG": "C.UTF-8",
        }

    def managed_server(self):
        """Prepares what the app needs to start a server of its own: the jar in its place, and
        the Java of `record_java`."""
        with socket.socket() as s:
            if s.connect_ex(("127.0.0.1", MANAGED_PORT)) == 0:
                raise ui.UiError(f"port {MANAGED_PORT} is in use: the app would take that server for its own")
        shutil.rmtree(self.data, ignore_errors=True)
        (self.data / "server").mkdir(parents=True)
        (self.data / "server/Suwayomi-Server.jar").symlink_to(Path(self.args.jar).resolve())
        self.record_java()

    def record_java(self):
        """Gives the app, from its next start, a Java that writes down each time it is run,
        before being the real one. The server goes without its WebView, which it would download."""
        shutil.rmtree(self.java, ignore_errors=True)
        (self.java / "bin").mkdir(parents=True)
        (self.java / "runs").touch()
        program = self.java / "bin/java"
        program.write_text(f"""#!/bin/sh
echo "$$ $*" >> '{self.java}/runs' || exit 1
if [ "$1" != -version ]; then
    [ ! -e '{self.java}/broken' ] || exit 1
    tries=0
    while [ -e '{self.java}/hold' ]; do
        [ $((tries += 1)) -le {HOLD_LIMIT * 10} ] || exit 1
        sleep 0.1
    done
fi
exec '{Path(shutil.which("java")).resolve()}' -Dsuwayomi.tachidesk.config.server.kcefEnabled=false "$@"
""")
        program.chmod(0o755)

    def java_runs(self):
        """(PID, arguments) of every Java the app ran since `record_java`, ended or not. Without
        a record it fails, instead of saying that there was none."""
        return [(int(line.split()[0]), line) for line in (self.java / "runs").read_text().splitlines()]

    def server_starts(self):
        """The PIDs of the servers among them; the others only ask for the version."""
        return [pid for pid, line in self.java_runs() if " -jar " in line]

    @contextlib.contextmanager
    def held_servers(self):
        """The servers the app starts meanwhile are processes that do not become Java yet: for
        the app, still starting. After HOLD_LIMIT they fail."""
        hold = self.java / "hold"
        hold.touch()
        try:
            yield
        finally:
            hold.unlink()

    def app_env(self, server, language):
        env = {**self.base_env(), "LANGUAGE": language}
        if self.java.exists():
            env["JAVA_HOME"] = str(self.java)
        if server != "managed":
            env["TRACO_SERVER"] = server or self.url
        return env

    def hand_over(self, *args):
        """Runs the app again: this second instance gives its files to the open one and ends."""
        subprocess.run([os.path.abspath(self.args.bin), *map(str, args)], env=self.app_env("managed", "en"),
                       cwd=self.work, check=True, timeout=20, capture_output=True)

    def send_file(self, path):
        """Gives the open app a file as `hand_over` does, but without waiting for it to answer."""
        bus = Gio.bus_get_sync(Gio.BusType.SESSION)
        bus.call(APP_ID, "/" + APP_ID.replace(".", "/"), "org.freedesktop.Application", "Open",
                 GLib.Variant("(asa{sv})", ([path.as_uri()], {})), None, Gio.DBusCallFlags.NO_AUTO_START, -1, None, None)
        bus.flush_sync()

    def start_app(self, *args, server=None, language="en", log="app.log"):
        """`server`: its address, or "managed" for the one the app starts (see managed_server)."""
        (self.work / "runtime").mkdir(mode=0o700, exist_ok=True)
        env = self.app_env(server, language)
        self.app = self.spawn("app", [os.path.abspath(self.args.bin), *map(str, args)], log, env=env)
        w = ui.Window(self.display)
        w.find("frame", "Traçô", timeout=30)
        return w

    def stop_app(self):
        return self.stop("app")


# --- Scenarios ---------------------------------------------------------------

SCENARIOS = []
NOT_IN_SNAP = set()  # they replace Java, which a Snap brings inside


def scenario(title, snap=True):
    def register(fn):
        if not snap:
            NOT_IN_SNAP.add(fn.__name__)
        SCENARIOS.append((fn.__name__, title, fn))
        return fn

    return register


class Check:
    def __init__(self, env, w):
        self.env, self.w = env, w

    def equal(self, got, want, what):
        if got != want:
            raise ui.UiError(f"{what}: got {got!r}, expected {want!r}")

    def saved(self, title, name, want, what, timeout=10):
        """Waits until the server has (page, read) for the chapter."""
        end = time.monotonic() + timeout
        while (got := self.env.chapter(title, name)) != want and time.monotonic() < end:
            time.sleep(0.25)
        self.equal(got, want, what)

    def true(self, cond, what):
        if not cond:
            raise ui.UiError(what)


def home(w):
    """Back to the library's grid, from a dialog, the reader, a manga or another section."""
    for _ in range(5):
        if w.find_all("button", "Manage categories"):
            return
        if not [f for f in w.frames() if ui.role(f) == "dialog"] and w.find_all("label", "Library"):
            w.click(w.find("label", "Library"))
            time.sleep(0.5)
            if w.find_all("button", "Manage categories"):
                return
        w.key("Escape")
        time.sleep(0.7)
    w.find("button", "Manage categories", timeout=5)


def section(w, title):
    w.click(w.find("label", title))
    time.sleep(1)


def card(w, title):
    return w.find("table cell", title, exact=False)


def open_manga(w, title):
    home(w)
    w.click(card(w, title))
    w.find("button", "Categories")
    time.sleep(1)


def reader_page(w, timeout=15):
    """(page, pages) the reader's HUD shows."""
    spots = itertools.cycle(("640", "660"))

    def probe():
        # Moving the pointer shows the HUD: a different spot each time, because a move back
        # to where it was, before the next frame, is no move for GTK.
        w.xdotool("mousemove", next(spots), "400")
        for n in w.find_all("label"):
            m = PAGE.match(ui.name(n))
            if m:
                return int(m[1]), int(m[2])
        return None

    return ui.wait(probe, timeout, "the page counter of the reader")


def wait_page(w, want, timeout=15):
    ui.wait(lambda: reader_page(w, 2) == want, timeout, f"page {want[0]} / {want[1]}")


def open_chapter(w, name, page):
    w.click(w.find("label", name))
    wait_page(w, page)
    time.sleep(1.5)  # the last image on the screen; progress is saved 0.8 s later


def close_reader(w):
    w.key("Escape")
    w.find("button", "Categories", timeout=10)
    time.sleep(2.5)  # the progress queue, on its own thread


def toast(w, text, timeout=15):
    return w.wait_text(text, exact=False, timeout=timeout)


def dialog_of(w, timeout=10):
    return ui.wait(lambda: next((f for f in w.frames() if ui.role(f) == "dialog"), None), timeout, "a dialog")


def choose_file(w, path, button="Open"):
    """Fills the GTK file dialog (in the app's tree, with GDK_DEBUG=no-portals): the path goes
    into its text field through AT-SPI, so that completion does not get in the way of typing."""
    dialog = dialog_of(w)
    if "Save" not in button:
        w.key("ctrl+l")
    field = ui.wait(lambda: next((n for n in ui.walk(dialog) if ui.role(n) == "text"
                                  and n.get_editable_text_iface() is not None), None), 10, "the path field")
    field.get_editable_text_iface().set_text_contents(str(path))
    time.sleep(0.5)
    w.key("Return")
    time.sleep(1.5)
    # A folder is entered, not chosen; Save may ask to replace.
    left = [f for f in w.frames() if ui.role(f) == "dialog"]
    if left:
        buttons = w.find_all("button", button, root=left[0])
        if buttons:
            w.press(buttons[0])
            time.sleep(1)


@scenario("Start: the library shows the manga with their unread chapters")
def s01_start(env, w, c):
    a, b = card(w, "Alpha"), card(w, "Beta")
    c.equal(ui.name(a), "Alpha 3", "Alpha's card (title and unread)")
    c.equal(ui.name(b), "Beta 1", "Beta's card")


@scenario("Navigation through the six sections, with the mouse and with Alt+1…6")
def s02_navigation(env, w, c):
    expected = {
        "Updates": ("button", "Check for new chapters  (F5)"),
        "History": ("label", "History"),
        "Browse": ("page tab", "Sources"),
        "Downloads": ("button", "Clear queue"),
        "Settings": ("grouping", "Library update"),
        "Library": ("button", "Manage categories"),
    }
    for title, (role, text) in expected.items():
        section(w, title)
        w.find(role, text)
    w.key("alt+6")
    w.find("grouping", "Library update")
    w.key("alt+1")
    w.find("button", "Manage categories")


@scenario("Search in the library (Ctrl+F)")
def s03_search(env, w, c):
    section(w, "Library")
    w.key("ctrl+f")
    w.type("bet")
    ui.wait(lambda: not w.find_all("table cell", "Alpha", exact=False), 10, "Alpha to be filtered out")
    card(w, "Beta")
    w.key("ctrl+a")
    w.key("BackSpace")
    card(w, "Alpha")
    w.key("Escape")


@scenario("Categories: create, assign to a manga and delete")
def s04_categories(env, w, c):
    section(w, "Library")
    w.press(w.find("button", "Manage categories"))
    dialog = w.find("dialog", "Categories")
    w.click(w.find("text", "New category", root=dialog))
    w.type("Favoritos")
    w.key("Return")
    ui.wait(lambda: any(x["name"] == "Favoritos" for x in categories(env)), 10, "the category on the server")
    w.key("Escape")
    open_manga(w, "Beta")
    w.press(w.find("button", "Categories"))
    dialog = w.find("dialog", "Manga categories")
    w.press(w.find("check box", "Favoritos", root=dialog))
    w.press(w.find("button", "Save", root=dialog))
    cid = next(x["id"] for x in categories(env) if x["name"] == "Favoritos")
    ui.wait(lambda: cid in manga_categories(env, "Beta"), 10, "Beta in the category on the server")
    w.key("Escape")
    section(w, "Library")
    w.find("label", "Favoritos")  # the library's category tabs
    w.press(w.find("button", "Manage categories"))
    dialog = w.find("dialog", "Categories")
    w.press(w.find("button", "Delete category", root=dialog))
    confirm = w.find_all("button", "Delete")
    if confirm:
        w.press(confirm[0])
    ui.wait(lambda: not any(x["name"] == "Favoritos" for x in categories(env)), 10, "the category deleted")
    w.key("Escape")
    c.true(in_library(env, "Beta"), "Beta stays in the library after deleting the category")


def categories(env):
    return env.gql("{ categories { nodes { id name } } }")["categories"]["nodes"]


def manga_categories(env, title):
    got = env.gql("query($id: Int!) { manga(id: $id) { categories { nodes { id } } } }", {"id": env.manga[title]})
    return [x["id"] for x in got["manga"]["categories"]["nodes"]]


@scenario("Details: mark as read and unread, filter and order of the chapters")
def s05_details(env, w, c):
    open_manga(w, "Alpha")
    w.wait_text("3 chapters · 3 unread")
    row = row_of(w, "Chapter 3")
    w.press(w.find("button", "Mark as read", root=row))
    ui.wait(lambda: env.chapter("Alpha", "Chapter 3")[1], 10, "chapter 3 read on the server")
    w.wait_text("3 chapters · 2 unread")
    w.press(w.find("toggle button", "Unread only"))
    w.gone("label", "Chapter 3")
    w.press(w.find("toggle button", "Unread only"))
    w.wait_text("Chapter 3")
    w.press(w.find("button", "Mark as unread", root=row_of(w, "Chapter 3")))
    ui.wait(lambda: not env.chapter("Alpha", "Chapter 3")[1], 10, "chapter 3 unread on the server")
    order = [t for t in ui.texts(w.frames()[0]) if t.startswith("Chapter ")]
    w.press(w.find("button", "Newest first"))
    time.sleep(1)
    after = [t for t in ui.texts(w.frames()[0]) if t.startswith("Chapter ")]
    c.equal(after, list(reversed(order)), "reversed order")
    w.press(w.find("button", "Oldest first"))


def row_of(w, chapter):
    node = w.find("label", chapter)
    for _ in range(4):
        node = node.get_parent()
        if ui.role(node) == "list item":
            return node
    raise ui.UiError(f"no row for {chapter}")


@scenario("Reader: progress stored on the server (finishing, resuming, rereading, moving on)")
def s06_reader_progress(env, w, c):
    open_manga(w, "Alpha")
    # A chapter of one page, closed without turning a page, is finished (regression of 5d4da56).
    open_chapter(w, "Chapter 1", (1, 1))
    close_reader(w)
    c.saved("Alpha", "Chapter 1", (0, True), "chapter of 1 page finished")
    # Resumed where it was; reading moves the position.
    env.set_chapter("Alpha", "Chapter 2", 12, False)
    open_chapter(w, "Chapter 2", (13, 20))
    w.key("space")
    w.key("space")
    wait_page(w, (15, 20))
    close_reader(w)
    c.saved("Alpha", "Chapter 2", (14, False), "position after two pages")
    # Opening it keeps its position (that no request is made: `opening_writes_nothing`).
    open_chapter(w, "Chapter 2", (15, 20))
    close_reader(w)
    c.equal(env.chapter("Alpha", "Chapter 2"), (14, False), "opening keeps the position")
    # The last page finishes it.
    open_chapter(w, "Chapter 2", (15, 20))
    w.key("End")
    wait_page(w, (20, 20))
    time.sleep(1.5)
    close_reader(w)
    c.saved("Alpha", "Chapter 2", (19, True), "the last page finishes")
    # A chapter read opens at its first page and keeps its position.
    open_chapter(w, "Chapter 2", (1, 20))
    close_reader(w)
    c.equal(env.chapter("Alpha", "Chapter 2"), (19, True), "rereading does not go back")
    # Forward from the end opens the next chapter where it was, and keeps it there.
    env.set_chapter("Alpha", "Chapter 3", 2, False)
    open_chapter(w, "Chapter 2", (1, 20))
    w.key("End")
    wait_page(w, (20, 20))
    time.sleep(1.5)
    w.key("bracketright")
    w.wait_text("Chapter 3")
    wait_page(w, (3, 5))
    time.sleep(1.5)
    close_reader(w)
    c.equal(env.chapter("Alpha", "Chapter 3"), (2, False), "next chapter resumed, position kept")
    c.equal(env.chapter("Alpha", "Chapter 2"), (19, True), "previous chapter kept")


@scenario("Reader: modes, fit, fullscreen and previous chapter")
def s07_reader_controls(env, w, c):
    env.set_chapter("Alpha", "Chapter 3", 2, False)
    open_manga(w, "Alpha")
    open_chapter(w, "Chapter 3", (3, 5))
    for mode in ("Double page", "Webtoon", "Single page"):
        w.key("m")
        reader_page(w)
        w.find("combo box", mode)
    w.key("z")
    reader_page(w)
    w.find("combo box", "Fit width")
    w.key("z"), w.key("z"), w.key("z")
    reader_page(w)
    w.find("combo box", "Fit page")
    # Without a window manager Xvfb does not grant full screen, so Esc would close the
    # reader: toggling twice only checks that F does not take the reader down.
    w.key("f")
    w.key("f")
    reader_page(w)
    w.key("bracketleft")
    w.wait_text("Chapter 2")
    reader_page(w)
    close_reader(w)
    c.equal(env.chapter("Alpha", "Chapter 3"), (2, False), "the controls keep the position")


@scenario("Reader: trying again after an error still goes back through the end of the previous chapter")
def s21_retry_going_back(env, w, c):
    env.set_chapter("Alpha", "Chapter 1", 0, False)
    env.set_chapter("Alpha", "Chapter 2", 0, False)
    open_manga(w, "Alpha")
    open_chapter(w, "Chapter 2", (1, 20))
    env.stop_server()
    w.key("BackSpace")  # before the first page: the previous chapter, at its last page
    w.wait_text("Could not open the chapter", timeout=40)
    env.start_server()
    w.press(w.find("button", "Try again"))
    wait_page(w, (1, 1))
    time.sleep(1.5)
    close_reader(w)
    c.equal(env.chapter("Alpha", "Chapter 1"), (0, False), "going back past the beginning does not finish the previous one")
    # Opened by itself, a chapter of one page is still finished after a retry.
    env.stop_server()
    w.click(w.find("label", "Chapter 1"))
    w.wait_text("Could not open the chapter", timeout=40)
    env.start_server()
    w.press(w.find("button", "Try again"))
    wait_page(w, (1, 1))
    c.saved("Alpha", "Chapter 1", (0, True), "opened directly, finishes after trying again")
    close_reader(w)


def set_mode(w, mode):
    """Cycles the reading modes (M) until `mode` is the one shown."""
    for _ in range(3):
        reader_page(w)
        if w.find_all("combo box", mode):
            return
        w.key("m")
    reader_page(w)
    w.find("combo box", mode)


@scenario("Progress without a server: notice on closing and sent again on reopening")
def s08_progress_offline(env, w, c):
    env.set_chapter("Alpha", "Chapter 2", 16, False)
    open_manga(w, "Alpha")
    open_chapter(w, "Chapter 2", (17, 20))
    env.stop_server()
    w.key("space")
    wait_page(w, (18, 20))
    time.sleep(8)  # the first attempt fails
    w.key("Escape")
    toast(w, "Could not save the reading progress", timeout=20)
    env.start_server()
    c.equal(env.chapter("Alpha", "Chapter 2"), (16, False), "server still without the position")
    w.click(w.find("label", "Chapter 2"))
    wait_page(w, (18, 20))
    c.saved("Alpha", "Chapter 2", (17, False), "position sent again on reopening")
    close_reader(w)


@scenario("History: go on reading and remove the entry")
def s09_history(env, w, c):
    env.set_chapter("Alpha", "Chapter 2", 4, False)  # the last chapter read, by its date
    section(w, "History")
    item = w.find("list item", "Continue reading")
    c.true(w.find_all("label", "Alpha", root=item), "Alpha's entry in the history")
    w.click(w.find("label", "Chapter 2", exact=False, root=item))
    reader_page(w)
    w.key("Escape")
    time.sleep(2)
    section(w, "History")
    before = env.chapter("Alpha", "Chapter 2")
    w.press(w.find("button", "Remove from history"))
    w.gone("button", "Remove from history")
    c.equal(env.chapter("Alpha", "Chapter 2"), before, "removing from the history keeps the progress")


@scenario("Reader: Home and End in webtoon mode, with the images already loaded")
def s20_webtoon_jump(env, w, c):
    env.set_chapter("Beta", "Chapter 1", 0, False)
    open_manga(w, "Beta")
    open_chapter(w, "Chapter 1", (1, 3))
    set_mode(w, "Webtoon")
    w.key("ctrl+minus", "ctrl+minus")  # narrower: the 3 pages fit in what is loaded ahead
    # Every image arrives and any save under way is over: only the jump itself can save.
    time.sleep(4)
    c.equal(env.chapter("Beta", "Chapter 1"), (0, False), "opening in webtoon mode keeps the position")
    w.key("End")
    c.saved("Beta", "Chapter 1", (2, True), "End in webtoon mode finishes the chapter")
    c.equal(reader_page(w), (3, 3), "counter after End")
    w.key("Home")
    c.saved("Beta", "Chapter 1", (0, True), "Home in webtoon mode stores the way back")
    c.equal(reader_page(w), (1, 3), "counter after Home")
    w.key("ctrl+plus", "ctrl+plus")
    set_mode(w, "Single page")
    close_reader(w)
    env.set_chapter("Beta", "Chapter 1", 0, False)


@scenario("Webtoon: changing the mode keeps the page and the position")
def s22_webtoon_rebuild(env, w, c):
    env.set_chapter("Alpha", "Chapter 2", 12, False)
    open_manga(w, "Alpha")
    open_chapter(w, "Chapter 2", (13, 20))
    for turn in ("first", "second"):  # the second one with the strip scrolled before
        for mode in ("Webtoon", "Single page"):
            set_mode(w, mode)
            time.sleep(3)
            c.equal(reader_page(w), (13, 20), f"page in {mode}, {turn} change")
            c.equal(env.chapter("Alpha", "Chapter 2"), (12, False), f"position in {mode}, {turn} change")
    # Scrolling is the reader's doing: saved, and kept by the next changes of mode.
    set_mode(w, "Webtoon")
    time.sleep(2)
    w.key("Page_Down", "Page_Down", "Page_Down")
    time.sleep(2)
    page = reader_page(w)
    c.true(page[0] > 13, f"scrolling moves on: {page}")
    c.saved("Alpha", "Chapter 2", (page[0] - 1, False), "scrolling stored")
    for mode in ("Single page", "Webtoon", "Single page"):
        set_mode(w, mode)
        time.sleep(2)
        c.equal(reader_page(w), page, f"page after scrolling, in {mode}")
    # Through the three modes at once: the strip is rebuilt before the scroll goes back to 0.
    set_mode(w, "Webtoon")
    time.sleep(2)
    for _ in range(3):
        with env.paused("app"):  # the keys arrive together, in one frame
            w.key("m", "m", "m")
        time.sleep(2)
        c.equal(reader_page(w), page, "page after going through the three modes at once")
        c.true(w.pixel(640, 400) == colors(page[0] + 1), "the image on the screen is the one of the page")
    set_mode(w, "Single page")
    c.equal(env.chapter("Alpha", "Chapter 2"), (page[0] - 1, False), "position after the changes")
    close_reader(w)


@scenario("Webtoon: chapter that fits on the screen")
def s23_webtoon_fits(env, w, c):
    use_webtoon(env, w, "Gamma")
    # Read before: nothing is saved without a move, and there is nowhere to move to.
    env.set_chapter("Gamma", "Chapter 1", 1, True)
    open_reader(w, "Chapter 1")
    time.sleep(3)
    c.equal(env.chapter("Gamma", "Chapter 1"), (1, True), "chapter read, just opened")
    page = reader_page(w)
    set_slider(w, 2)
    time.sleep(2)
    c.equal(reader_page(w), page, "counter after asking for a page with nowhere to scroll")
    c.equal(slider(w).get_value_iface().get_current_value(), page[0] - 1, "the slider goes back to the page shown")
    close_reader(w)
    c.equal(env.chapter("Gamma", "Chapter 1"), (1, True), "chapter read, closed without moving")
    # Not read: its last image is on the screen, so it is finished.
    env.set_chapter("Gamma", "Chapter 1", 0, False)
    open_reader(w, "Chapter 1")
    ui.wait(lambda: env.chapter("Gamma", "Chapter 1")[1], 10, "a chapter seen whole to be finished")
    close_reader(w)
    # The last two pages on the screen together: finished, at the page it opened at.
    env.set_chapter("Gamma", "Chapter 2", 6, False)
    open_reader(w, "Chapter 2")
    ui.wait(lambda: env.chapter("Gamma", "Chapter 2")[1], 10, "the last two pages seen to finish the chapter")
    c.equal(env.chapter("Gamma", "Chapter 2"), (6, True), "no made-up movement")
    close_reader(w)


@scenario("Webtoon: images that change the height of the pages when they arrive")
def s24_webtoon_heights(env, w, c):
    use_webtoon(env, w, "Gamma")
    env.set_chapter("Gamma", "Chapter 3", 5, False)  # a short page between two tall ones
    open_reader(w, "Chapter 3")
    time.sleep(4)
    c.equal(env.chapter("Gamma", "Chapter 3"), (5, False), "position after the images arrive")
    c.equal(reader_page(w), (6, 12), "page after the images arrive")
    w.key("ctrl+minus")
    time.sleep(2)
    c.equal(reader_page(w), (6, 12), "page after changing the width")
    w.key("ctrl+plus")
    time.sleep(2)
    c.equal(env.chapter("Gamma", "Chapter 3"), (5, False), "position after changing the width")
    set_slider(w, 8)
    c.saved("Gamma", "Chapter 3", (8, False), "position slider stored")
    c.equal(reader_page(w), (9, 12), "page asked for with the slider")
    w.key(*["Page_Down"] * 4)  # a page of 2280 pixels, on a screen of 790
    ui.wait(lambda: env.chapter("Gamma", "Chapter 3")[0] > 8, 10, "the scroll to be saved")
    close_reader(w)


@scenario("Webtoon: manual mark pending while the chapter opens")
def s25_webtoon_mark(env, w, c):
    env.set_chapter("Gamma", "Chapter 1", 0, False)  # before the list loads: its button shows it
    use_webtoon(env, w, "Gamma")
    with env.paused("server"):
        w.press(w.find("button", "Mark as read", root=row_of(w, "Chapter 1")))
        w.click(w.find("label", "Chapter 1"))
        time.sleep(12)  # the reader waits 10 s for the mark, then opens without it
    reader_page(w)
    time.sleep(4)
    c.equal(env.chapter("Gamma", "Chapter 1"), (0, True), "the mark prevails over the geometry")
    close_reader(w)
    c.equal(env.chapter("Gamma", "Chapter 1"), (0, True), "and after closing")


@scenario("Webtoon: reducing the width on the last page but one does not finish the chapter")
def s28_webtoon_narrower(env, w, c):
    # Narrower pages make the strip shorter: GTK moves the scroll to its new end before the
    # page is brought back to the top, with the last one, loaded ahead, below the screen.
    use_webtoon(env, w, "Alpha")
    env.set_chapter("Alpha", "Chapter 2", 18, False)
    open_reader(w, "Chapter 2")
    time.sleep(4)
    c.equal(reader_page(w), (19, 20), "page on opening")
    c.equal(env.chapter("Alpha", "Chapter 2"), (18, False), "position on opening")
    w.key("ctrl+minus")
    time.sleep(3)
    c.equal(reader_page(w), (19, 20), "page with the reduced width")
    c.equal(env.chapter("Alpha", "Chapter 2"), (18, False), "position with the reduced width")
    close_reader(w)
    c.equal(env.chapter("Alpha", "Chapter 2"), (18, False), "position after closing")
    # Going to the end is still what finishes it, and a new width does not undo that.
    open_reader(w, "Chapter 2")
    time.sleep(3)
    w.key("End")
    c.saved("Alpha", "Chapter 2", (19, True), "End finishes")
    w.key("ctrl+plus")
    time.sleep(2)
    close_reader(w)
    c.equal(env.chapter("Alpha", "Chapter 2"), (19, True), "it stays finished")


@scenario("Webtoon: last image that arrives while the width changes")
def s29_webtoon_late_image(env, w, c):
    use_webtoon(env, w, "Alpha")
    env.set_chapter("Alpha", "Chapter 2", 18, False)
    with through_proxy(env) as (w, between):
        def last_image(q, v):
            return q.startswith("GET ") and q.split("?")[0].endswith("/page/19")

        for turn in range(3):  # before the new layout, or after it: as it happens
            image = between.rule(last_image, hold=True)
            open_manga(w, "Alpha")
            open_reader(w, "Chapter 2")
            c.true(image.arrived.wait(15), "last image requested before it appears")
            with env.paused("app"):  # the key and the image reach the app together
                w.key("ctrl+minus" if turn % 2 == 0 else "ctrl+plus")
                image.release()
                time.sleep(0.5)
            time.sleep(3)
            c.equal(reader_page(w), (19, 20), "page after the image and the width")
            close_reader(w)
            c.equal(env.chapter("Alpha", "Chapter 2"), (18, False), "position after the image and the width")
        # On the last page before its image: finished once it arrives, not before.
        image = between.rule(last_image, hold=True)
        open_reader(w, "Chapter 2")
        c.true(image.arrived.wait(15), "last image requested")
        w.key("End")
        c.saved("Alpha", "Chapter 2", (19, False), "last page without the image")
        saves = between.count("updateChapter")
        w.key("ctrl+minus")
        time.sleep(2)
        c.equal(env.chapter("Alpha", "Chapter 2"), (19, False), "new width, still without the image")
        image.release()
        c.saved("Alpha", "Chapter 2", (19, True), "the arrival of the image finishes")
        close_reader(w)
        c.equal(between.count("updateChapter") - saves, 1, "stored only once")


def use_webtoon(env, w, title):
    """The manga open, its chapters read in webtoon mode."""
    env.set_chapter(title, "Chapter 2", 0, False)
    open_manga(w, title)
    open_reader(w, "Chapter 2")
    set_mode(w, "Webtoon")
    close_reader(w)


def open_reader(w, name):
    w.click(w.find("label", name))
    reader_page(w)


def slider(w):
    reader_page(w)
    return w.find("slider")


def set_slider(w, page):
    """Asks for a page (from 0) with the reader's position slider."""
    slider(w).get_value_iface().set_current_value(page)


@scenario("Settings: update filter stored on the server")
def s10_settings(env, w, c):
    section(w, "Settings")
    switch = [n for n in w.find_all("switch", "Skip manga with unread chapters") if "toggle" in ui.actions(n)][0]
    c.true(settings(env)["excludeUnreadChapters"], "filter on by default")
    w.act(switch, "toggle")
    ui.wait(lambda: not settings(env)["excludeUnreadChapters"], 10, "the filter off on the server")
    section(w, "Library")
    section(w, "Settings")
    switch = [n for n in w.find_all("switch", "Skip manga with unread chapters") if "toggle" in ui.actions(n)][0]
    c.true(not switch.get_state_set().contains(ui.Atspi.StateType.CHECKED), "switch off on coming back")


def settings(env):
    return env.gql("{ settings { excludeUnreadChapters } }")["settings"]


@scenario("Settings: a refused change goes back to the server's value, with another edit in between")
def s26_settings_recovery(env, w, c):
    a, b = ("Download new chapters", "autoDownloadNewChapters"), ("Save as CBZ", "downloadAsCbz")
    with through_proxy(env) as (w, between):
        def setting(row):
            return env.gql("{ settings { autoDownloadNewChapters downloadAsCbz } }")["settings"][row[1]]

        def switch(row):
            return [n for n in w.find_all("switch", row[0]) if "toggle" in ui.actions(n)][0]

        def shown(row):
            return switch(row).get_state_set().contains(ui.Atspi.StateType.CHECKED)

        section(w, "Settings")
        ui.wait(lambda: switch(a).get_state_set().contains(ui.Atspi.StateType.SENSITIVE), 10, "the settings")
        c.equal((setting(a), setting(b), shown(a), shown(b)), (False,) * 4, "everything off at the start")
        loads = between.count("aboutServer { version } }")
        between.rule(lambda q, v: "setSettings" in q and a[1] in v["s"], fail=True)
        recovery = between.rule(lambda q, v: "downloadAsCbz" in q and "setSettings" not in q, hold=True)
        w.act(switch(a), "toggle")
        toast(w, "Error saving")
        c.true(recovery.arrived.wait(10), "recovery load started")
        w.act(switch(b), "toggle")
        ui.wait(lambda: setting(b), 10, "B saved")
        time.sleep(1)
        recovery.release()
        ui.wait(lambda: not shown(a), 10, "A as the server has it")
        c.true(shown(b), "B kept")
        time.sleep(3)
        c.equal((setting(a), setting(b), shown(a), shown(b)), (False, True, False, True), "screen and server the same")
        c.equal(between.count("aboutServer { version } }") - loads, 2, "loads: the discarded one and the one that counted")
        w.act(switch(b), "toggle")
        ui.wait(lambda: not setting(b), 10, "B back as it was")


@contextlib.contextmanager
def through_proxy(env):
    """The app started again, with a proxy (see proxy.py) between it and the server."""
    env.stop_app()
    between = proxy.Proxy(env.url)
    try:
        yield env.start_app(server=between.url), between
    finally:
        env.stop_app()  # the runner starts it again, straight on the server
        between.close()


@scenario("Updates: a request accepted during the fifth failure in a row is followed")
def s27_update_after_failures(env, w, c):
    env.stop_app()
    between = proxy.Proxy(env.url)
    try:
        # The app follows an update from its start: four checks fail, the fifth is held.
        status = "libraryUpdateStatus"
        between.rule(lambda q, v: status in q, times=4, fail=True)
        fifth = between.rule(lambda q, v: status in q, fail=True, hold=True)
        w = env.start_app(server=between.url)
        section(w, "Updates")
        c.true(fifth.arrived.wait(30), "fifth query on its way")
        w.press(w.find("button", "Check for new chapters  (F5)"))
        ui.wait(lambda: between.count("updateLibrary"), 15, "the update to be accepted")
        time.sleep(1)
        fifth.release()
        ui.wait(lambda: between.count(status) > 5, 10, "a check made after the update was accepted")
        said = ui.wait(lambda: [t for t in ui.texts(w.frames()[0]) if re.search(
            "Library updated|skipped by|ended before|Lost contact", t)], 20, "how the update ended")
        c.true("Lost contact" not in said[0], f"did not lose contact: {said[0]}")
        w.find("button", "Check for new chapters  (F5)")
    finally:
        env.stop_app()
        between.close()


@scenario("Updates: new chapter found by the check (F5)")
def s11_updates(env, w, c):
    # A chapter is new only if fetched 5 minutes after the manga entered the library
    # (NEW_CHAPTER_MARGIN_S); before that it belongs to the initial batch.
    # The filters would skip Alpha, with unread chapters or, run alone, not started.
    env.gql("mutation { setSettings(input: {settings: {excludeUnreadChapters: false, excludeNotStarted: false,"
            " excludeCompleted: false}}) { settings { excludeNotStarted } } }")
    time.sleep(max(0, env.seeded + 310 - time.monotonic()))
    comic(env.server_root / "local" / "Alpha" / "Chapter 4.cbz", 2)
    section(w, "Updates")
    w.press(w.find("button", "Check for new chapters  (F5)"))
    ui.wait(lambda: w.find_all("label", "Chapter 4", exact=False), 90, "chapter 4 in the updates")
    env.refresh_chapters("Alpha")
    c.true("Chapter 4" in env.chapters["Alpha"], "chapter 4 on the server")


@scenario("Downloads: ask for the next chapter from the menu and see the queue")
def s12_downloads(env, w, c):
    # The local source's chapters are already on disk: Suwayomi takes the request and
    # drops it. A real download needs an online source (not exercised here).
    open_manga(w, "Beta")
    w.press(w.find("toggle button", "Download chapters"))
    time.sleep(1)
    item = ui.wait(lambda: next((n for n in ui.walk(w.frames()[0], hidden=True)
                                 if ui.role(n) == "button" and ui.name(n) == "Next chapter"), None), 10, "the download menu")
    w.act(item)
    toast(w, "1 chapter queued for download")
    section(w, "Downloads")
    w.find("button", "Clear queue")


@scenario("Backup: create and restore through the interface")
def s13_backup(env, w, c):
    env.set_chapter("Alpha", "Chapter 2", 7, True)
    target = env.files / "e2e.tachibk"
    section(w, "Settings")
    w.click(w.find("list item", "Create backup"))
    choose_file(w, target, button="Save")
    ui.wait(lambda: target.exists() and target.stat().st_size > 0, 60, "the backup file")
    c.equal(target.read_bytes()[:2], b"\x1f\x8b", "backup in gzip")
    # What the backup has and the server no longer does: the restore brings it back.
    env.set_chapter("Alpha", "Chapter 2", 0, False)
    in_library(env, "Beta", False)
    w.click(w.find("list item", "Restore backup"))
    choose_file(w, target)
    w.wait_text("Restore “e2e.tachibk”?", exact=False)
    w.press(w.find("button", "Restore"))
    toast(w, "Backup restored", timeout=90)
    c.saved("Alpha", "Chapter 2", (7, True), "progress of the backup restored")
    c.true(in_library(env, "Beta"), "manga removed after the backup is back in the library")
    c.true(in_library(env, "Alpha"), "Alpha stays in the library")


def in_library(env, title, change=None):
    """Whether the manga is in the library; with `change`, puts it there or takes it out first."""
    if change is not None:
        env.gql("mutation($id: Int!, $in: Boolean!) { updateManga(input: {id: $id, patch: {inLibrary: $in}}) { manga { id } } }",
                {"id": env.manga[title], "in": change})
    return env.gql("query($id: Int!) { manga(id: $id) { inLibrary } }", {"id": env.manga[title]})["manga"]["inLibrary"]


@scenario("Local file: CBZ (PNG and TIFF) with the page remembered")
def s14_local_comic(env, w, c):
    section(w, "Library")
    w.key("ctrl+o")
    choose_file(w, env.files / "sample.cbz")
    wait_page(w, (1, 2))
    w.key("space")
    wait_page(w, (2, 2))
    time.sleep(1)
    w.key("Escape")
    home(w)
    w.key("ctrl+o")
    choose_file(w, env.files / "sample.cbz")
    wait_page(w, (2, 2))
    w.key("Escape")
    config = json.loads(env.config.read_text())
    c.true("sample.cbz" in json.dumps(config), "page of the file in config.json")


@scenario("Local file: PDF, damaged PDF and image folder in natural order")
def s15_local_pdf_folder(env, w, c):
    section(w, "Library")
    w.key("ctrl+o")
    choose_file(w, env.files / "simple.pdf")
    wait_page(w, (1, 2))
    w.key("space")
    wait_page(w, (2, 2))
    w.key("Escape")
    w.key("ctrl+o")
    choose_file(w, env.files / "sample.cbz")  # then the damaged PDF next to it
    w.key("Escape")
    damaged = env.files / "damaged.pdf"
    c.true(damaged.exists(), "damaged PDF made")
    w.key("ctrl+o")
    choose_file(w, damaged)
    w.wait_text("Could not open the file")
    c.true(env.app.poll() is None, "app alive after the damaged PDF")
    w.key("Escape")
    time.sleep(1)
    home(w)
    w.key("ctrl+shift+o")
    choose_file(w, env.files / "images")
    # The pages in natural order (1, 2, 10), told by their colors.
    for page, image in enumerate((1, 2, 10), 1):
        wait_page(w, (page, 3))
        ui.wait(lambda: w.pixel(640, 400) == colors(image), 10, f"image {image}.png as page {page}")
        w.key("space")
    w.key("Escape")


@scenario("Tracking: the manga's dialog says that no service is connected")
def s16_tracking(env, w, c):
    open_manga(w, "Alpha")
    w.press(w.find("button", "Tracking"))
    dialog = ui.wait(lambda: next(iter(w.find_all("dialog")), None), 10, "the tracking dialog")
    w.wait_text("No service connected", root=dialog)
    w.key("Escape")


@scenario("Browse: tabs of sources and extensions without installed sources")
def s17_browse(env, w, c):
    section(w, "Browse")
    w.wait_text("No sources")
    w.press(w.find("page tab", "Extensions"))
    time.sleep(2)
    c.true(env.app.poll() is None, "app alive in the extensions tab")
    w.press(w.find("page tab", "Sources"))


@scenario("Quit with Ctrl+Q")
def s18_quit(env, w, c):
    section(w, "Library")
    w.key("ctrl+q")
    code = env.app.wait(15)
    env.procs.pop("app", None)
    c.equal(code, 0, "exit code")


@scenario("Without a server, in Portuguese, file from the command line")
def s19_offline_portuguese(env, w, c):
    env.stop_app()  # still open when run alone: a second instance would only hand it the file
    dead = f"http://127.0.0.1:{free_port()}"

    def quit_app(w):
        w.key("Escape")
        w.wait_text("Não foi possível iniciar o servidor")
        w.find("button", "Tentar novamente")
        w.key("ctrl+q")
        c.equal(env.app.wait(15), 0, "exit code")
        env.procs.pop("app", None)

    w = env.start_app(env.files / "sample.cbz", server=dead, language="pt", log="app-pt.log")
    reader_page(w)
    c.true(w.find_all("combo box", "Página única"), "reader in Portuguese")
    w.key("End")
    wait_page(w, (2, 2))
    time.sleep(1.5)  # the position is saved 0.8 s later
    quit_app(w)
    # Another instance opens the file where that one left it.
    w = env.start_app(env.files / "sample.cbz", server=dead, language="pt", log="app-pt.log")
    wait_page(w, (2, 2))
    quit_app(w)


def running(pid):
    return Path(f"/proc/{pid}").exists()


def quit_from(env, w, c, *keys):
    """Quits with Ctrl+Q, right after `keys`; no Java the app ran may outlive it."""
    with env.paused("app"):  # they reach the app together: apart, a Ctrl+Q while the screen changes may be lost
        w.key(*keys, "ctrl+q")
    c.equal(env.app.wait(15), 0, "exit code")
    env.procs.pop("app", None)
    ui.wait(lambda: not [pid for pid, _ in env.java_runs() if running(pid)], 15, "every Java to end")


def library_ready(w):
    w.find("button", "Manage categories", timeout=90)


@scenario("Only local files: no server, no Java and no download, whatever the file", snap=False)
def s30_local_only(env, w, c):
    env.stop_app()
    env.managed_server()
    (env.data / "server/Suwayomi-Server.jar").unlink()  # needed, it would be downloaded
    with tarfile.open(env.files / "local.cbt", "w") as tar:
        for i in (1, 2, 10):
            tar.add(env.files / f"images/{i}.png", f"{i}.png")
    comic(env.files / "local.cbz", 3)
    shutil.copy(env.files / "simple.pdf", env.files / "local.pdf")
    shutil.copytree(env.files / "images", env.files / "local images")
    opened = {"local.cbz": 3, "local.cbt": 3, "sample.cbr": 1, "local.pdf": 2, "local images": 3,
              "images/1.png": 3, "damaged.pdf": None}
    for name, pages in opened.items():
        w = env.start_app(env.files / name, server="managed")
        if pages is None:
            w.wait_text("Could not open the file")
        else:
            wait_page(w, (1, pages))
            w.key("End")
            wait_page(w, (pages, pages))
        time.sleep(1)
        quit_from(env, w, c)  # from the reader: closing it must not start the server either
        c.equal(env.java_runs(), [], f"Java run with {name}")
    c.true("local.cbz" in env.config.read_text(), "page of the file in config.json")
    # In the same session: remembered page, another file, and the app opened again without one.
    w = env.start_app(env.files / "local.cbz", server="managed")
    wait_page(w, (3, 3))
    env.hand_over(env.files / "local.pdf")
    wait_page(w, (2, 2))
    env.hand_over()
    time.sleep(2)
    wait_page(w, (2, 2))
    quit_from(env, w, c)
    c.equal(env.java_runs(), [], "Java run after several files")
    c.equal([p.name for p in env.data.rglob("*")], ["server"], "what is in the data folder")


@scenario("From a local file to the library and back: one server, started once and kept", snap=False)
def s31_local_to_library(env, w, c):
    env.stop_app()
    env.managed_server()
    comic(env.files / "mixed.cbz", 2)
    w = env.start_app(env.files / "mixed.cbz", server="managed")
    wait_page(w, (1, 2))
    c.equal(env.java_runs(), [], "Java run while reading")
    # Everything that asks for the server, while it starts: it cannot be ready before the end.
    with env.held_servers():
        w.key("Escape")
        w.wait_text("Starting server…")
        servers = ui.wait(env.server_starts, 15, "the server's process")
        runs = env.java_runs()
        for _ in range(2):
            env.hand_over(env.files / "mixed.cbz")
            wait_page(w, (1, 2))
            w.key("Escape")
            w.wait_text("Starting server…")
            env.hand_over()
            w.wait_text("Starting server…")
        c.true(running(servers[0]), "server still starting after every request")
    library_ready(w)
    c.equal(env.java_runs(), runs, "Java run for the first request and for all of them")
    c.equal(len(servers), 1, "servers started")
    section(w, "Browse")
    w.wait_text("No sources")  # it answers: none installed
    env.hand_over(env.files / "mixed.cbz")
    wait_page(w, (1, 2))
    time.sleep(2)
    c.true(running(servers[0]), "server kept while reading a local file")
    w.key("Escape")
    w.wait_text("No sources")
    c.equal(env.java_runs(), runs, "Java run after going back")
    quit_from(env, w, c)


@scenario("Opened without a file, the app starts its server; quitting while it starts leaves none", snap=False)
def s32_quit_while_starting(env, w, c):
    env.stop_app()
    env.managed_server()
    w = env.start_app(server="managed")
    ui.wait(env.server_starts, 15, "the server to start by itself")
    quit_from(env, w, c)
    # Leaving a local file starts it: quit at once, and at several moments of the start.
    for delay in (None, 0, 0.3, 0.8, 1.5):
        w = env.start_app(env.files / "simple.pdf", server="managed")
        reader_page(w)
        if delay is None:
            quit_from(env, w, c, "Escape")
            continue
        w.key("Escape")
        time.sleep(delay)
        quit_from(env, w, c)
    # And with the server certainly starting: its process exists and has not become Java.
    before = env.server_starts()
    w = env.start_app(env.files / "simple.pdf", server="managed")
    reader_page(w)
    with env.held_servers():
        w.key("Escape")
        started = ui.wait(lambda: env.server_starts()[len(before):], 15, "the server's process")
        w.wait_text("Starting server…")
        c.true(running(started[0]), "server still starting when quitting")
        quit_from(env, w, c)
        c.equal(env.server_starts(), before + started, "servers started by the time it quit")


@scenario("A server that fails to start: local files still open, and trying again works", snap=False)
def s33_failure_and_retry(env, w, c):
    env.stop_app()
    env.managed_server()
    (env.java / "broken").touch()
    comic(env.files / "failure.cbz", 2)
    w = env.start_app(env.files / "failure.cbz", server="managed")
    wait_page(w, (1, 2))
    w.key("Escape")
    w.wait_text("Could not start the server")
    env.hand_over(env.files / "failure.cbz")
    wait_page(w, (1, 2))
    w.key("Escape")
    w.wait_text("Could not start the server")
    c.equal(len(env.server_starts()), 1, "starts before asking to try again")
    (env.java / "broken").unlink()
    w.press(w.find("button", "Try again"))
    library_ready(w)
    c.equal(len(env.server_starts()), 2, "starts after trying again")
    # Once it was in use: it stops, and trying again brings it back.
    os.kill(env.server_starts()[-1], signal.SIGKILL)
    w.wait_text("The server has stopped")
    w.press(w.find("button", "Try again"))
    library_ready(w)
    c.equal(len(env.server_starts()), 3, "starts after the server stopped")
    quit_from(env, w, c)


@scenario("External server: no request while reading a local file, used after it, and not stopped")
def s34_external_server(env, w, c):
    env.stop_app()
    if not env.snap:  # it brings its Java inside
        env.record_java()
    between = proxy.Proxy(env.url)
    try:
        w = env.start_app(env.files / "simple.pdf", server=between.url)
        reader_page(w)
        time.sleep(2)
        c.equal(between.received, [], "requests while reading")
        w.key("Escape")
        card(w, "Alpha")
        w.key("ctrl+q")
        c.equal(env.app.wait(15), 0, "exit code")
        env.procs.pop("app", None)
        c.true(env.server_up(), "external server still answering")
        if not env.snap:
            c.equal(env.java_runs(), [], "Java run with an external server")
            found = subprocess.run(["pgrep", "-f", f"rootDir={env.data}"], capture_output=True, text=True)
            c.equal((found.returncode, found.stdout), (1, ""), "servers of the app's own (1: none; more: pgrep failed)")
    finally:
        env.stop_app()
        between.close()


@scenario("A file that arrives while the reader closes stays open")
def s35_file_while_closing(env, w, c):
    comic(env.files / "closing.cbz", 2)
    comic(env.files / "arriving.cbz", 3)
    for _ in range(5):
        env.send_file(env.files / "closing.cbz")
        wait_page(w, (1, 2))
        with env.paused("app"):  # the key and the file reach the app together
            w.key("Escape")
            env.send_file(env.files / "arriving.cbz")
        time.sleep(1)
        wait_page(w, (1, 3))
        w.key("Escape")
        w.find("button", "Manage categories")


# --- Runner ------------------------------------------------------------------


def main():
    parser = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    parser.add_argument("--jar", required=True, help="Suwayomi-Server jar (the version the app pins)")
    parser.add_argument("--bin", default=str(ROOT / "linux/target/release/traco"))
    parser.add_argument("--output", default=str(ROOT / "e2e-results"))
    parser.add_argument("--only", nargs="*", help="scenarios to run, by name or its start (s06); the setup always runs")
    parser.add_argument("--keep", action="store_true", help="keep the temporary folder")
    parser.add_argument("--explore", action="store_true",
                        help="set everything up, write the session to OUTPUT/session.json and wait (for writing scenarios)")
    args = parser.parse_args()
    unknown = [o for o in args.only or [] if not any(key.startswith(o) for key, _, _ in SCENARIOS)]
    if unknown:
        parser.error(f"no such scenario: {' '.join(unknown)}")

    def interrupted(signum, frame):
        raise KeyboardInterrupt(f"signal {signum}")

    signal.signal(signal.SIGTERM, interrupted)
    signal.signal(signal.SIGINT, interrupted)
    env = Env(args)
    results = []
    try:
        env.write_fixtures()
        env.start_server()
        env.seed_library()
        env.start_display()
        w = env.start_app()
        card(w, "Alpha")
        if args.explore:
            session = {"display": env.display, "bus": os.environ["DBUS_SESSION_BUS_ADDRESS"], "url": env.url,
                       "work": str(env.work), "manga": env.manga, "chapters": env.chapters}
            (env.out / "session.json").write_text(json.dumps(session, indent=1))
            print(f"exploring: {env.out / 'session.json'}; Ctrl+C to stop", flush=True)
            while env.app.poll() is None:
                time.sleep(1)
            return 0
        for key, title, fn in SCENARIOS:
            if args.only and not any(key.startswith(o) for o in args.only):
                continue
            if env.snap and key in NOT_IN_SNAP:
                print(f"➖ {key} {title}: not with the Snap", flush=True)
                continue
            if env.procs.get("app") is None or env.app.poll() is not None:
                if key != "s19_offline_portuguese":
                    w = env.start_app()
            start = time.monotonic()
            try:
                fn(env, w, Check(env, w))
                status, detail = "ok", ""
            except Exception as e:
                status, detail = "FAIL", f"{type(e).__name__}: {e}"
                w.screenshot(env.out / f"{key}.png")
                (env.out / f"{key}.txt").write_text(traceback.format_exc() + "\n" + safe_dump(w))
                try:
                    home(w)
                except Exception:
                    pass
            seconds = time.monotonic() - start
            results.append((key, title, status, detail, seconds))
            print(f"{'✅' if status == 'ok' else '❌'} {key} {title} ({seconds:.0f} s){' — ' + detail if detail else ''}", flush=True)
    finally:
        env.close()
    write_report(env.out, results)
    failed = [r for r in results if r[2] != "ok"]
    print(f"\n{len(results) - len(failed)} of {len(results)} passed; report in {env.out / 'report.md'}")
    return 1 if failed or not results else 0


def safe_dump(w):
    try:
        return w.dump()
    except Exception as e:
        return f"(no tree: {e})"


def write_report(out, results):
    lines = ["# Traçô: end-to-end test through the interface", "", "| Scenario | Result | Time | Detail |", "|---|---|---|---|"]
    for key, title, status, detail, seconds in results:
        lines.append(f"| {key}: {title} | {'✅' if status == 'ok' else '❌'} | {seconds:.0f} s | {detail.replace('|', '/')} |")
    (out / "report.md").write_text("\n".join(lines) + "\n")


if __name__ == "__main__":
    sys.exit(main())
