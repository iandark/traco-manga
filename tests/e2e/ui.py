"""Drives the Traçô window through the accessibility tree (AT-SPI), the way
Selenium drives a page through the DOM: widgets are found by role and name,
clicked through their accessible action or with the pointer (xdotool), and
read back. Nothing here knows about Traçô's screens; see run.py."""

import subprocess
import time

import gi

gi.require_version("Atspi", "2.0")
from gi.repository import Atspi  # noqa: E402

TIMEOUT = 20.0

# GTK 4 reports widget positions relative to the window's content, without the
# margin its client-side decoration keeps for the shadow; under Xvfb with no
# window manager the window sits at 0,0, so the pointer needs this margin added.
# Measured with GTK 4.24 (a button drawn at 261,525 is reported at 251,515).
SHADOW = 10


class UiError(AssertionError):
    pass


def _app(name):
    desktop = Atspi.get_desktop(0)
    for i in range(desktop.get_child_count()):
        app = desktop.get_child_at_index(i)
        if app is not None and (app.get_name() or "").lower().startswith(name):
            return app
    return None


def _showing(node):
    try:
        states = node.get_state_set()
        return states.contains(Atspi.StateType.SHOWING) and states.contains(
            Atspi.StateType.VISIBLE
        )
    except Exception:  # a node gone while walking
        return False


def walk(node, hidden=False):
    """Every node under `node` (itself included), skipping hidden subtrees."""
    stack = [node]
    while stack:
        current = stack.pop()
        if current is None or (not hidden and current is not node and not _showing(current)):
            continue
        yield current
        try:
            count = current.get_child_count()
        except Exception:
            continue
        for i in reversed(range(count)):
            try:
                stack.append(current.get_child_at_index(i))
            except Exception:
                pass


def role(node):
    try:
        return node.get_role_name()
    except Exception:
        return ""


def name(node):
    try:
        return node.get_name() or ""
    except Exception:
        return ""


def actions(node):
    try:
        iface = node.get_action_iface()
    except Exception:
        return []
    if iface is None:
        return []
    return [iface.get_action_name(i) for i in range(iface.get_n_actions())]


def texts(root):
    """Names of the labels shown under `root`, in tree order."""
    return [name(n) for n in walk(root) if role(n) == "label" and name(n)]


class Window:
    def __init__(self, display, app="traco"):
        self.display = display
        self.app_name = app

    # -- finding -----------------------------------------------------------

    def app(self, timeout=TIMEOUT):
        return wait(lambda: _app(self.app_name), timeout, "the app on the accessibility bus")

    def frames(self):
        app = self.app()
        return [app.get_child_at_index(i) for i in range(app.get_child_count())]

    def find_all(self, role_name=None, text=None, root=None, exact=True):
        roots = [root] if root is not None else self.frames()
        found = []
        for r in roots:
            for n in walk(r):
                if role_name and role(n) != role_name:
                    continue
                if text is not None:
                    got = name(n)
                    if (got != text) if exact else (text.lower() not in got.lower()):
                        continue
                found.append(n)
        return found

    def find(self, role_name=None, text=None, root=None, exact=True, timeout=TIMEOUT):
        what = f"{role_name or 'widget'} {text!r}"
        return wait(
            lambda: next(iter(self.find_all(role_name, text, root, exact)), None),
            timeout,
            what,
        )

    def gone(self, role_name=None, text=None, root=None, exact=True, timeout=TIMEOUT):
        what = f"{role_name or 'widget'} {text!r} to go away"
        wait(lambda: not self.find_all(role_name, text, root, exact), timeout, what)

    def has_text(self, text, root=None, exact=True):
        return bool(self.find_all("label", text, root, exact))

    def wait_text(self, text, root=None, exact=True, timeout=TIMEOUT):
        return self.find("label", text, root, exact, timeout)

    # -- acting ------------------------------------------------------------

    def act(self, node, action="click"):
        iface = node.get_action_iface()
        names = actions(node)
        if action not in names:
            raise UiError(f"{role(node)} {name(node)!r} has no action {action!r}: {names}")
        iface.do_action(names.index(action))
        time.sleep(0.3)

    def click(self, node, button=1, double=False):
        """Clicks the middle of the node with the pointer, scrolling it into view first."""
        x, y = self.reveal(node)
        args = ["mousemove", str(x), str(y), "click"]
        if double:
            args += ["--repeat", "2"]
        self.xdotool(*args, str(button))
        time.sleep(0.4)

    def press(self, node):
        """The accessible click when there is one, else the pointer."""
        if "click" in actions(node):
            self.act(node)
        else:
            self.click(node)

    def reveal(self, node, height=800, top=8, bottom=110):
        """Scrolls with the wheel, over the node's column, until it is on the screen and
        above the strip at the bottom where toasts appear (when it can scroll that far)."""
        x, y = self.center(node)
        last = None
        for _ in range(40):
            if top <= y <= height - bottom or (y == last and top <= y <= height - top):
                return x, y
            self.xdotool("mousemove", str(x), str(height // 2), "click", "5" if y > height // 2 else "4")
            time.sleep(0.15)
            last = y
            x, y = self.center(node)
        raise UiError(f"{role(node)} {name(node)!r} stays off the screen")

    def center(self, node):
        comp = node.get_component_iface()
        if comp is None:
            raise UiError(f"{role(node)} {name(node)!r} has no position")
        ext = comp.get_extents(Atspi.CoordType.WINDOW)
        if ext.width <= 0 or ext.height <= 0:
            raise UiError(f"{role(node)} {name(node)!r} has no size")
        return SHADOW + ext.x + ext.width // 2, SHADOW + ext.y + ext.height // 2

    def key(self, *keys):
        self.xdotool("key", "--clearmodifiers", *keys)
        time.sleep(0.4)

    def type(self, text):
        self.xdotool("type", "--delay", "30", text)
        time.sleep(0.3)

    def move_away(self):
        self.xdotool("mousemove", "5", "400")

    def xdotool(self, *args):
        subprocess.run(
            ["xdotool", *args],
            env={"DISPLAY": self.display, "PATH": "/usr/bin:/bin"},
            check=True,
        )

    def screenshot(self, path):
        subprocess.run(
            ["import", "-display", self.display, "-window", "root", str(path)],
            check=False,
            capture_output=True,
        )

    def pixel(self, x, y):
        """The color (red, green, blue) on the screen at that point."""
        out = subprocess.run(
            ["import", "-display", self.display, "-window", "root", "-crop", f"1x1+{x}+{y}", "-depth", "8", "rgb:-"],
            check=True,
            capture_output=True,
        ).stdout
        return tuple(out[:3])

    # -- debugging -----------------------------------------------------------

    def dump(self, root=None, depth=0, out=None):
        lines = [] if out is None else out
        roots = [root] if root is not None else self.frames()
        for r in roots:
            self._dump(r, depth, lines)
        return "\n".join(lines)

    def _dump(self, node, depth, lines):
        if depth and not _showing(node):
            return
        acts = actions(node)
        label = f"{role(node)} {name(node)!r}"
        if acts:
            label += f" {acts}"
        lines.append("  " * depth + label)
        try:
            count = node.get_child_count()
        except Exception:
            return
        for i in range(count):
            self._dump(node.get_child_at_index(i), depth + 1, lines)


def wait(probe, timeout, what):
    end = time.monotonic() + timeout
    last_error = None
    while True:
        try:
            got = probe()
        except Exception as e:  # the tree changes under us
            got, last_error = None, e
        if got:
            return got
        if time.monotonic() > end:
            detail = f" ({last_error})" if last_error else ""
            raise UiError(f"timed out waiting for {what}{detail}")
        time.sleep(0.25)
