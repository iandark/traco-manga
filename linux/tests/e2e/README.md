# End-to-end test through the interface

`run.py` uses Traçô the way a person would, in the manner of Selenium: it finds the widgets by
role and name in the accessibility tree (AT-SPI), clicks, types, reads the screen and checks in
Suwayomi-Server what was stored. The scenarios are listed at the end of the run and in
[docs/FEATURES.md](../../../docs/FEATURES.md).

```sh
cargo build --release --locked --manifest-path linux/Cargo.toml
python3 linux/tests/e2e/run.py --jar ~/.local/share/traco/server/Suwayomi-Server.jar
```

- `--jar`: the jar of Suwayomi-Server, in the version set in `linux/src/server.rs` (the same one that the app
  downloads on its first run).
- `--bin`: the executable to test (default: `linux/target/release/traco`). It can also be the
  executable of a package or of another version.
- `--only s06 s08`: only these scenarios, by their name or its beginning (the preparation always
  runs). Each scenario prepares what it needs and can run by itself; a name that matches
  nothing is an error.
- `--output DIR`: report (`report.md`), logs and, for each failure, the screenshot and the
  tree of widgets. Default: `e2e-results/`.
- `--explore`: prepares everything and waits, writing the display and the bus to `DIR/session.json`,
  to write new scenarios.

With the Snap, installed with strict confinement in a disposable virtual machine (needs
Podman and `/dev/kvm`; the scenarios are optional):

```sh
linux/tests/e2e/snap.sh dist/traco-v1.0.0-x86_64.snap e2e-results/snap s06 s13
```

There the app uses the D-Bus session of the machine's user, which snapd requires, and not one of its own. The
run has the limit of one hour of `packaging/vm/vm.sh`. Whatever results there are, they are also copied
after a failure; without a complete `report.md`, the run fails and says so. Ctrl+C does not
stop the machine: use `podman ps` and `podman rm --force`.

Use the default version, Ubuntu 26.04. With `VM_RELEASE=24.04`, the test does not find some of the
widgets in the accessibility tree, although they appear in the screenshots: s06, s13 and s26
fail (December 2026; cause not investigated). The Snap on 24.04 is covered by the release tests.

Requirements: Xvfb, xdotool, ImageMagick (`import`), dbus-daemon, at-spi2-core,
python-gobject and Java 21. On Arch: `pacman -S xorg-server-xvfb xdotool imagemagick
at-spi2-core python-gobject jre21-openjdk`.

## Isolation

Everything belongs to the test itself: a temporary folder with HOME and the XDG folders, a server on a free port
(s30 to s33 test the server that the app itself starts, always on port 4567: they fail if it is taken, so
they cannot run with Traçô open nor side by side, and the Snap, with its own Java, skips them)
with new data, an X display chosen by Xvfb and a D-Bus session with the accessibility
bus. Nothing of the user's is read or changed, and the test only stops the processes that it started, also when
it receives SIGINT or SIGTERM. Runs side by side need an `--output` each.
The server and the manga of the local source are created in each run;
the sample files (CBZ with PNG and TIFF, PDFs) come from `packaging/release-test`.

## Failures and delays of the server

`proxy.py` stands between the app and the server in the scenarios that have to refuse or hold back an
answer at an exact moment. `Env.paused` suspends a process of the test itself (the server,
or the app, so that several keys arrive in the same frame).

`Env.record_java` gives the app a Java that writes down each run before being the real one: a
scenario sees even the runs that already ended. Inside `Env.held_servers`, a server that the app
starts stays pending until the scenario lets it go, for at most 60 s.

Xvfb has 10 s to say which display it uses; after that, or if it exits or answers something
else, the preparation fails and points to `xvfb.log`. The tests of this part run without X or a server:

```sh
python3 -m unittest discover linux/tests/e2e
```

## What it does not cover

- Online sources, extensions, repositories, real downloads and trackers: they depend on the network
  and on accounts.
- Every order of the server's answers: the scenarios exercise the server stopped while a chapter
  opens (s25), the refused change with another edit in between (s26) and the request accepted
  during the fifth failure (s27). The others are covered by the tests in Rust.
- Dragging the position slider with the mouse: s23 and s24 change its value through AT-SPI.
- The `F5` key (s11 uses the button), the page resumed from History and the click on the cover.
- The absence of requests: the scenarios check the final state on the server. That opening a
  chapter sends nothing is checked by `opening_writes_nothing`, in Rust.
- Wayland and fullscreen: Xvfb runs without a window manager.
- The test takes about 7 minutes, most of them waiting for the 5 minutes after which a
  chapter counts as new in Updates (`NEW_CHAPTER_MARGIN_S`).
- It does not run in CI.

## Implementation details

- GTK 4 reports the position of the widgets without the margin of the window's shadow; `ui.SHADOW`
  makes up for it, measured on GTK 4.24.
- The file dialogs are GTK's own, in the app itself (`GDK_DEBUG=no-portals`), and the path
  goes into the field through AT-SPI's `EditableText` interface, without typing, so that
  completion does not interfere.
