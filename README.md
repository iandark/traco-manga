<p align="center">
  <img src="data/icons/hicolor/128x128/apps/dev.pages.traco_manga.Traco.png" width="128" height="128" alt="Traçô icon">
</p>

<h1 align="center">Traçô</h1>

Native manga and comic reader for Linux (GTK4 + libadwaita, in Rust) and for
macOS (SwiftUI + AppKit), with online sources through extensions. Website: <https://traco-manga.pages.dev>.

**Read responsibly.** Using Traçô with works you don't own is expressly discouraged,
unless the rights holders offer them for free. See [Responsible use](#responsible-use).

The extensions are Android APKs and do not run in native code, so Traçô uses
[Suwayomi-Server](https://github.com/Suwayomi/Suwayomi-Server) as its backend.
It runs the extensions on the JVM and exposes a GraphQL API. Traçô starts and
stops the server by itself; the interface is 100% native.

It also opens comics from disk, in the formats supported by
[YACReader](https://github.com/YACReader/yacreader) and MComix: CBZ, CBR, CB7,
CBT (and the equivalent ZIP, RAR, 7z and TAR), PDF, image folders and single
images.

## Requirements

On macOS: macOS 15 or later and Apple silicon; Java comes with the app. On Linux:

- GTK ≥ 4.14, libadwaita ≥ 1.5
- libarchive (comic archives)
- Java 21+ (looked up in `JAVA_HOME`, `PATH`, SDKMAN and `/usr/lib/jvm/default`)
- Rust (only to build from source)

## Installation

All packages are in the [Releases](../../releases), for Linux x86_64 and for macOS,
with the version in the file name. In the examples below, replace `1.0.0` with the
version you downloaded. Each release includes a `traco-v<VERSION>-SHA256SUMS`
file; to verify the downloads, run
`sha256sum -c --ignore-missing traco-v1.0.0-SHA256SUMS` in the folder where they
are.

### macOS (`.dmg`)

Open `traco-v<VERSION>-macos-arm64.dmg` and drag Traçô to Applications.

The app is not notarized by Apple, so macOS blocks it the first time. After trying to open
it, go to System Settings → Privacy & Security, click *Open Anyway* next to Traçô and
confirm. Only do this with a file from the Releases of this repository.

The first time that the library is opened, it downloads Suwayomi-Server (183 MB); local files need
nothing else. To remove, delete the app; its data is in
`~/Library/Containers/dev.pages.traco-manga.Traco`. What differs from Linux, and how to build
it, is in [`macos`](macos/README.md). The sections below are about Linux.

### From source

1. Install the build dependencies:

   ```sh
   # Arch Linux
   sudo pacman -S --needed git rust pkgconf gtk4 libadwaita libarchive jdk21-openjdk

   # Fedora
   sudo dnf install git cargo gcc pkgconf-pkg-config gtk4-devel libadwaita-devel libarchive-devel java-21-openjdk

   # Debian 13+ / Ubuntu 24.04+ / Linux Mint 22+
   sudo apt install git cargo build-essential pkg-config libgtk-4-dev libadwaita-1-dev libarchive-dev openjdk-21-jre
   ```

   If your distribution's Rust is too old, install it with
   [rustup](https://rustup.rs).

2. Clone, build and install for your user (in `~/.local`):

   ```sh
   git clone https://github.com/iandark/traco-manga.git
   cd traco-manga
   ./install.sh
   ```

   `install.sh` builds in release mode and installs the binary to
   `~/.local/bin/traco`, the application menu entry and the icons. It accepts an
   optional prefix, for example `./install.sh ~/apps`. To just run it without
   installing, use `cargo run --release`.

3. Open Traçô from the application menu or run `traco` (if `~/.local/bin` is in
   your `PATH`).

To update, run `git pull && ./install.sh` in the source folder. To uninstall:

```sh
rm -f ~/.local/bin/traco ~/.local/share/applications/dev.pages.traco_manga.Traco.desktop
rm -f ~/.local/share/metainfo/dev.pages.traco_manga.Traco.metainfo.xml
rm -f ~/.local/share/icons/hicolor/*/apps/dev.pages.traco_manga.Traco.png
rm -rf ~/.local/share/doc/traco
```

### Debian / Ubuntu (`.deb`)

Requires Debian 13+, Ubuntu 24.04+ or Linux Mint 22+ (because of glibc 2.39,
GTK 4.14 and libadwaita 1.5).
`apt` installs the dependencies, including Java 21:

```sh
sudo apt install ./traco_1.0.0_amd64.deb
```

To remove: `sudo apt remove traco`.

### Fedora / openSUSE (`.rpm`)

```sh
sudo dnf install ./traco-1.0.0-1.x86_64.rpm      # Fedora
sudo zypper install ./traco-1.0.0-1.x86_64.rpm   # openSUSE
```

The package depends on GTK 4, libadwaita, libarchive and Java 21 or
later, which are installed with it. To remove: `sudo dnf remove traco` (or `sudo zypper remove traco`).

### AppImage

The AppImage runs on distributions with glibc 2.39 or later (Debian 13+, Ubuntu
24.04+, Linux Mint 22+, Fedora 40+). It already bundles the GTK libraries, but
needs Java 21+ installed on the system. The AppImage mounts itself with FUSE: its runtime
brings its own copy of libfuse, so the `libfuse2` package is not needed, but the system must
offer `/dev/fuse` to the user and the `fusermount` helper, which most desktops already have
(package `fuse3` or `fuse`):

```sh
chmod +x traco-v1.0.0-x86_64.AppImage
./traco-v1.0.0-x86_64.AppImage
```

Without FUSE (for example in containers without `/dev/fuse`), run `./traco-v1.0.0-x86_64.AppImage --appimage-extract-and-run`.
This leaves the extracted files in `/tmp/appimage_extracted_*`, always in the same
folder; it can be deleted with the app closed.

### Flatpak

The Flatpak includes Java itself and uses the GNOME 50 runtime, downloaded from
Flathub during installation:

```sh
flatpak remote-add --user --if-not-exists flathub https://dl.flathub.org/repo/flathub.flatpakrepo
flatpak install --user ./traco-v1.0.0-x86_64.flatpak
flatpak run dev.pages.traco_manga.Traco
```

To remove: `flatpak uninstall --user dev.pages.traco_manga.Traco`.

### Snap

It includes Java, runs with strict
confinement and is tested on Ubuntu 24.04 and 26.04. `--dangerous` is what `snap` asks for
in any file that does not come from the Snap Store; it does not loosen the confinement.
The base, the GNOME platform and the graphics drivers are downloaded from the Store:

```sh
sudo snap install --dangerous ./traco-v1.0.0-x86_64.snap
snap run traco-manga
```

The app sees the files in your home folder, except hidden ones; anything else opens
through the file dialog. To open comics on other disks from the file manager or the
command line: `sudo snap connect traco-manga:removable-media`. To update, install the new file
the same way. To remove: `sudo snap remove traco-manga`, which keeps a copy of your data
(`snap saved`), or `sudo snap remove --purge traco-manga`, which does not.

### Tarball (prebuilt binary)

Requires glibc 2.39+, GTK 4.14+, libadwaita 1.5+ and Java 21+ on the system:

```sh
tar -xzf traco-v1.0.0-x86_64-linux-gnu.tar.gz
./traco-v1.0.0-x86_64-linux-gnu/install-release.sh   # installs to ~/.local
```

`install-release.sh` also accepts an optional prefix. To uninstall, use the same commands
as for an [installation from source](#from-source).

## Data and server

On first run, Traçô downloads from GitHub the Suwayomi-Server version it was tested with
(set in `src/server.rs`) and checks its size and SHA-256. An existing jar is kept, even an
older or newer one placed there by hand; one cut short is downloaded again, and replaced only
once the new one was checked, without touching the data folder. A jar that cannot be read is
not removed: Java reports the problem.

| Path | Contents |
|---|---|
| `~/.local/share/traco/server/Suwayomi-Server.jar` | server |
| `~/.local/share/traco/data/` | database, extensions, downloads, `server.conf` |
| `~/.local/share/traco/data/server.log` | server output |
| `~/.config/traco/config.json` | reader preferences |

In the Flatpak, these folders are in `~/.var/app/dev.pages.traco_manga.Traco/`. In the Snap, the
first three are in `~/snap/traco-manga/common/.local/share/traco/`, and the preferences in
`~/snap/traco-manga/current/.config/`.

Traçô starts the server listening only on `127.0.0.1:4567`, without WebUI, tray
or browser. These options are passed as JVM properties (`-D`), apply only to that
run and do not change `server.conf`. Without an X11 display (`DISPLAY`), the
extensions' WebView (CEF) is also turned off this way, because without X, CEF
crashes the server; on Wayland, Xwayland is enough. If a server is already
responding on the port, it is reused and is not stopped on exit. To use a remote
server: `TRACO_SERVER=https://host traco`. Plain `http://` is accepted only for a
server on the same computer (`localhost`, `127.0.0.1`, `::1`), because tracker logins
and backups would cross the network unencrypted; on a network you trust, you can accept
that with `TRACO_ALLOW_HTTP=1`. Certificates are always checked.

## Interface language

English, Portuguese and Spanish. Traçô opens in the system language; if it is
none of the three, it opens in English. To use another one just for the app, set
`LANGUAGE`: `LANGUAGE=es traco`. The notes for each version (changelog) are in
English only.

For developers: the texts are written in English in the code, inside `t("…")` or
`tr!("… {value}", value)`, and the translations are in `src/i18n/catalog.rs`.
`cargo test` fails if any is missing.

## Browse

- **Sources**: the installed sources, grouped by language. Each source opens on
  popular, latest or search, with infinite scrolling. Manga already in the
  library appear dimmed and with a star.
- **Global search**: the field at the top searches all sources in the chosen
  languages, in parallel; sources with results appear as they respond.
- **Extensions**: install, update and remove, with a filter by name. The available
  ones follow the chosen languages and the 18+ content filter (side panel, from
  the button at the top right); the installed ones always appear.
- **Repositories**: extensions come from community repositories; add the
  index URL (`index.min.json` or `index.pb`) in *Extensions → Repositories*.

The default source languages are the interface language and English (plus the
system language, if different).

## Updates, history and downloads

- **Updates**: new chapters in the library, grouped by day. The update button (or
  `F5`) checks all sources for new chapters and shows the progress. The initial
  batch of chapters of each manga does not count as new.
- **History**: the last opened chapter of each manga. Click to continue reading;
  the cover opens the manga. Removing from the history only hides the entry (the
  server does not delete history; the reading progress remains saved).
- **Downloads**: queue with live progress, pause/resume, remove from the queue and
  clear. To download, use the download button in the chapter list (next, next
  5/10, all unread), a chapter's context menu or the button in the updates.
  Downloaded chapters open without internet.

## Settings

Library update filters (skip manga with unread chapters, not started or
completed; all three are on by default), automatic update interval,
automatic download of new chapters and CBZ format. These options are stored on
the server.

## Categories, backup and tracking

- **Categories**: list button at the top of the library to create, rename, reorder
  and delete. On the manga screen, *Categories* chooses that manga's; when adding
  a manga to the library the choice opens by itself, if there are categories.
- **Backup** (Settings): restores `.tachibk` files from Mihon, Tachiyomi or
  Suwayomi (merging with the current library; warns about missing sources and
  services) and creates backups in the same format.
- **Tracking** (Settings): AniList, MyAnimeList, Kitsu, Shikimori, Bangumi and
  MangaUpdates. The OAuth login opens the browser and returns to the app by itself
  (a temporary local port receives the callback). On the manga screen, *Tracking*
  links the title and adjusts status, chapters and score; the progress is sent
  when the reader closes.

## Reader

Three modes, chosen per manga (the default is inferred from the genres: manhwa,
manhua and webtoon open in continuous scrolling; the rest in single page, right
to left):

- **Single page** and **double page**: the cover and wide pages stand alone in
  double page; the direction (manga or western) is switched in the HUD.
- **Webtoon**: continuous scrolling. Only the pages near the screen stay at full
  resolution; the others become a thumbnail with the same aspect ratio, so memory
  stays stable even in long chapters.

In the paged modes, the **fit** (HUD selector or `Z`) works as in YACReader and
MComix: **fit page**, **fit width** (scrolls vertically), **fit height** (scrolls
horizontally) or **original size**. When the page exceeds the screen, the wheel
and the arrows scroll to the edge before turning the page.

Progress is saved on the server as you read; reaching the last page (with its image
on the screen) marks the chapter as read, also in a chapter of one page. Opening a
chapter saves nothing by itself: a chapter already read opens at its first page, to
read it again, and keeps its position until you turn a page. A position the server
did not confirm is reported when the reader closes; opening the chapter again sends
it again. At the end of the chapter, moving forward opens the next one where you
left it.

## Local files

The open button in the library (`Ctrl+O`, or `Ctrl+Shift+O` for a folder) opens a
comic from disk in the reader, even with the server starting or down. You can
also open files from the file manager ("Open with") or the command line, and then the
server, with its Java, only starts when you leave the reader for the library:
`traco file.cbz` (in the Flatpak,
`flatpak run --file-forwarding dev.pages.traco_manga.Traco @@ file.cbz @@`).

- **CBZ, CBR, CB7 and CBT** (and ZIP, RAR, 7z and TAR): read by libarchive, which
  detects the format from the contents (a `.cbr` that is really a ZIP opens
  normally). The images are extracted to a temporary folder, deleted when the
  reader closes.
- **PDF**: each page is rendered by [hayro](https://github.com/LaurenzV/hayro), in a
  helper process (the app's own executable) limited to about 1 GiB of memory and 20
  seconds per page. A page that goes past either shows an error; the reader stays
  open. PDFs that need a password are not supported.
- **Image folder**, or a **single image** (opens its folder starting at that image;
  in the Flatpak, only the image).

Pages follow the natural order of the names (`2.jpg` before `10.jpg`). Mode,
direction and fit apply to all local files, and the last page read in each file is
stored in `~/.config/traco/config.json`.

## Shortcuts

| Key | Action |
|---|---|
| `Alt+1` … `Alt+6` | switch section |
| `Ctrl+F` or `/` | search the library (in Browse: global search) |
| `F5` or `Ctrl+R` | refresh the current section (library, sources, or chapters in the details) |
| `Ctrl+O` / `Ctrl+Shift+O` | open file / image folder |
| `Ctrl+Q` | quit |

In the reader:

| Key | Action |
|---|---|
| `←` `→` / `H` `L` / `A` `D` | page to the side (follows the direction) |
| `Space` `PgDn` / `PgUp` `Backspace` | next / previous |
| `↓` `↑` / `J` `K` | scroll (webtoon, or page larger than the screen) or next/previous |
| `Home` / `End` | first / last page |
| `]` `N` / `[` `P` | next / previous chapter |
| `M` | switch mode |
| `Z` | switch fit (page, width, height, original size) |
| `Ctrl` `+` `-` or `Ctrl`+wheel | column width (webtoon) |
| `F` `F11` or double click | fullscreen |
| `Tab` or click in the center | show/hide HUD |
| `Esc` | leave fullscreen / close the reader |

Clicking the left or right third of the screen turns the page in paged mode.

## Status

- [x] Stage 1: managed backend, library with categories, search and cover grid
- [x] Stage 2: manga details and reader (single page, double page, webtoon)
- [x] Stage 3: browse sources, global search, extensions and repositories
- [x] Stage 4: updates, history, downloads and settings
- [x] Stage 5: categories, backup and tracking

## Releases and changelog

Before creating the tag, move the notes from the "Unreleased" section of
`CHANGELOG.md` to a section with the new version: the app shows that text when
clicking the version, in Settings → About, and a development build also shows
what is under "Unreleased". Also add the version and its date to
`data/dev.pages.traco_manga.Traco.metainfo.xml`, which software centers read; a test
fails if it is missing.

Each release is created by pushing a `vX.Y.Z` tag that matches the version in
`Cargo.toml` (for example, `git tag v1.0.0 && git push origin v1.0.0`). GitHub
Actions tests and builds the app on Linux x86_64 and on macOS, publishes the six installable
formats of Linux and the disk image of macOS, and attaches SHA-256 checksums, the source commit and the build information.

The four builds run in parallel, and one job joins their files into a single set, which
must have exactly those files, of this version and commit
([`packaging/release_files.py`](packaging/release_files.py)). Before publishing, that set
is installed and opened in containers of Linux Mint, Fedora and Ubuntu 24.04 and 26.04, and the
Snap in virtual machines of both releases of Ubuntu; the disk image, in macOS 15, 26 and 27. It only continues if nothing fails, and publishes those
same files. After publishing, it repeats the tests with the published files in every
supported distribution.

To validate without publishing, start the `Release` workflow by hand, from any branch: it
does the same up to the tests and never publishes. `distros` adds environments to the
required ones, such as `all`.

A tag is only published if its packages come with what the licenses of the third-party components ask for,
such as the source of the included Java; see [`packaging/licenses`](packaging/licenses/README.md#obligations-and-how-they-are-met).

Locally, with Podman (and `/dev/kvm`, for the Snap), from committed changes:

```sh
packaging/build-local.sh                                       # the six formats, in dist/
packaging/build-local.sh dist snap                             # only the Snap
packaging/release-test/release_test.py run --artifacts dist    # the whole matrix
```

With `BUILD_TEST_ROOT`, a folder, both keep their downloads there for the next time; see
[`packaging/cache`](packaging/cache/README.md).

See [`packaging/release-test`](packaging/release-test/README.md) and, about the
licenses of what the packages contain, [`packaging/licenses`](packaging/licenses/README.md).

The release notes are generated from the PRs since the previous release, grouped
by the labels configured in `.github/release.yml`; they do not depend on commit
messages. To keep the changelog concise and useful, use short PR titles aimed at
people who use the app and apply one of the labels `enhancement`, `bug`,
`documentation` or `maintenance`. Internal changes with no impact on users can
get `skip-changelog`.

## Responsible use

**Using Traçô to read works you don't own is expressly discouraged.** Use it with copies you
acquired lawfully, or with works whose authors or publishers allow them to be read for free.

- **Independent authors.** The creator of Traçô encourages reading independent authors who offer
  their work for free, such as [Pepper&Carrot](https://www.peppercarrot.com), by David Revoy. If you
  enjoy a work, support its author: buy it, donate or recommend it.
- **Against piracy.** Traçô and its creator do not support, encourage or endorse piracy. The app was
  not made to get around payment, subscriptions or copy protection, and must not be used for that.
- **No content included.** Traçô is only a reader. The project does not host, sell, index or
  distribute works, and the app comes with no sources or extension repositories configured.
- **Third-party extensions.** Extensions, repositories and websites belong to third parties and have
  no ties to Traçô. Being compatible with them is not an endorsement. Before adding one, check that
  it is authorized to offer the works.
- **Free software values.** Traçô shares the ideas of free software: freedom to use, study, change and
  share. Its code is open, under the Apache 2.0 license, and we encourage the use of free, quality
  apps. Free software is not piracy: it exists because its authors allow it.
- **Authors and publishers.** Traçô respects copyright. As the project stores no works, removal
  requests should go to whoever hosts them. For anything about the app or its website,
  [open an issue on GitHub](../../issues).

Each person is responsible for how they use the app and for following the laws of their country.
Works, names and trademarks mentioned belong to their owners, with no ties to Traçô. This notice is
guidance and does not change the terms of the app's license.

## License

[Apache License 2.0](LICENSE). Whoever redistributes Traçô, changed or not, keeps the attributions in [`NOTICE`](NOTICE).
