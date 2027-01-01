# Traçô for macOS

Native app in Swift, in development, with the functions of the Linux app: local files, and the library,
sources, extensions, updates, downloads, trackers and backup of a Suwayomi server. Requires macOS 15.
Tested only on macOS 27.3 with Apple silicon; for Intel, it compiles and was not run.

## Building

Needs Xcode 27, Rust and Python 3.11 or later.

```sh
./prepare.sh                # static libraries, Java and test files, in .build/; again when they change
xcodebuild -project Traco.xcodeproj -scheme Traco -destination 'platform=macOS' test
```

After `prepare.sh`, the project also opens and runs in Xcode. For both processors: `./prepare.sh arm64
x86_64` (after `rustup target add` of the other one, such as `x86_64-apple-darwin`), and `ARCHS="arm64 x86_64" ONLY_ACTIVE_ARCH=NO` in `xcodebuild`.

## Parts

| Folder | What it has |
| --- | --- |
| `Traco` | The app, in SwiftUI. `DecoderClient.swift` talks to the service |
| `Traco/Look` | The look of the Linux app: the colors of the themes, the window without a title bar, and the buttons, fields, rows and pages that the screens are made of |
| `Traco/Reading` | The reader. `Reader.swift` has the page, the images and the keys; the canvases, in AppKit, show them |
| `Traco/Server` | The Suwayomi server: its files, its process, its API, the queue that saves the progress, its settings and the backup |
| `Traco/Browsing` | The library, the details of a manga, the updates, the history, the sources, the search, the downloads and the trackers |
| `Supervisor` | Runs Java, and ends it when the app ends |
| `Decoder` | The XPC service, the only process that opens files from outside |
| `DecoderCore` | Archives (libarchive), images (Image I/O), PDF (hayro) and the limits. Also compiled in the tests |
| `PDFCore` | hayro behind a C interface, in Rust: the renderer and version of the Linux app |
| `Shared` | What the app and the service agree on, and which files are pages |
| `TracoTests` | Tests. `make_corpus.py` writes the files that they open, from those of `packaging/release-test` |
| `TracoE2E` | Tests in the interface (XCUITest), run by `e2e.py` |

## End-to-end tests

```sh
./e2e.py                                      # everything
./e2e.py --only ReaderE2E LibraryE2E/testCategories
```

They operate the app as a person would, against a real Suwayomi-Server started for the run with sample manga, with
the proxy of the Linux tests between them to refuse or hold requests. The app under test has another identifier
(`io.github.iandark.Traco.E2E`), so the library and the preferences of the installed one are not touched. Logs and the
result (`.xcresult`, with a screenshot of each failure) go to `.build/e2e-results`.

macOS asks for the password before it lets the tests use the mouse and the keyboard, and they are taken while it runs:
do not use the computer meanwhile. The sample files show up in the recent items of the system. Not covered: real extensions, downloads from the internet, and the login in trackers.

The rules come from the Linux app and are tested with the same cases: `linux/src/book.rs`, `linux/src/pdf.rs`,
`linux/src/reader.rs`, `linux/src/progress.rs`, `linux/src/api.rs`, `linux/src/server.rs`, `linux/src/search.rs`, `linux/src/source.rs`, `linux/src/updates.rs`,
`linux/src/settings.rs`, `linux/src/tracking.rs`, `linux/src/theme.rs` (the colors) and `linux/src/style.css` (the look). A change in one must be made in the other.

## Release

```sh
./release.sh OUTPUT                     # the disk image and the source code of its Java, after prepare.sh
./check_release.py OUTPUT --run         # checks them, installs the app in a new folder and opens a comic
./cask.sh OUTPUT                        # the Homebrew cask
```

`release.yml` does the first two for each tag, together with Linux: the files of both are published at once, or
none. The version is the one of `linux/Cargo.toml`. `check_release.py` requires, among other things, that each
program has only the permissions of its file in `Config`, that all of them run on macOS 15, and that the notices
are there; with `--server`, also that the app downloads and starts the server.

The signature is ad hoc, which needs no account of Apple. macOS blocks the app when it comes from the internet, until
the user allows it in System Settings → Privacy & Security. `APP_IDENTIFIER` makes a trial app with data of its own.

To avoid that block, the Apple Developer Program (paid) gives a "Developer ID Application" certificate. Save the access
to the notarization with `xcrun notarytool store-credentials traco`, run
`SIGN_IDENTITY="Developer ID Application: NAME (TEAM)" NOTARY_PROFILE=traco ./release.sh OUTPUT`, and check with
`./check_release.py OUTPUT --notarized`. This was never tried, and `release.yml` does not do it.

The end-to-end tests do not run there: they need somebody to allow the use of the mouse and the keyboard. Run
`e2e.py` before each release.

## The reader

The keys are those of the Linux app: arrows, `H` `L` `A` `D` `J` `K` `S` `W`, `Space`, `Page Up`, `Page Down`,
`Backspace`, `Home`, `End`, `M` (mode), `Z` (fit), `F` (full screen), `Tab` (page bar) and `Esc`. With `⌘`: `O`
opens, `1` `2` `3` choose the mode, `+` and `-` change the width of the webtoon. In a chapter, `]` or `N` goes to
the next and `[` or `P` to the previous one. Outside the reader, `⌘1` to `⌘6` change the section, `⌘F` searches
and `⌘R` reloads.

What differs from Linux:

- **The bars are over the page**, the options at the top and the page slider at the bottom, and hide by themselves.
  With VoiceOver they stay.
- **A trackpad gesture turns one page.** In a page larger than the screen it only scrolls, and the next
  gesture turns. Pinching changes the width of the webtoon, and the place in the page is kept.
- **A double click makes it full screen only in the center**, so that fast clicks on the sides just turn pages.
- **The reason why a page failed stays over it**, instead of a notice that goes away.
- **An image opened alone shows the others of its folder only if the app can read the folder**: the sandbox gives
  access to what was chosen, so normally only the image is shown. Open the folder to read all of it.

The texts are in `Localizable.xcstrings`, in English, Portuguese and Spanish; the ones that Linux also has are equal.

Measured on 2026-12-29, before version 1.1.0, on a MacBook M1 Pro with a CBZ of 384 MB and 120 pages. In a build that was
not optimized: first page in 0.4 s. In an optimized one: one lost frame in 1918 scrolling at up to 4000 points per
second at 120 Hz, no CPU while still, and memory peaks of at most 210 MB, adding the app and the service.

## The server

The first screen that needs it starts it, never a local file nor the general settings. The app opens in the
files the first time, and then where it was. The first start downloads Suwayomi-Server (183 MB), which must have
the size and the SHA-256 of the release in `ServerFiles.swift`, the same as in `linux/src/server.rs`. It is kept, with its
data and log, in `Application Support/Suwayomi` of the container of the app.

What differs from Linux:

- **Java comes with the app**, made by `prepare.sh`; no other one is used.
- **The server asks for a password**, new at each start and passed in a file that only the user reads, because
  any program of the computer can reach a local port.
- **The supervisor ends Java when the app ends**, also when it crashes or is killed: it notices that its input closed.
  Java gets 10 s to close its data. Only if the supervisor itself is killed does Java stay.
- **Everything is in the App Sandbox**, Java included. Java alone may run code that it generates and load the
  libraries that Suwayomi carries.
- **A start that Suwayomi does not finish is tried again**, up to 3 times: v2.4.2373 may use its settings before it reads them.
- **Files go up in a session of their own**: with a password, the server takes a backup only with the cookies that
  it gave in another answer.
- **Another server can be used**, in the settings, with the password in the Keychain. It needs HTTPS, except in this computer.

A firewall that asks about each program, such as LuLu, holds the download until it is allowed.
Java is another program for it, and needs the network for the sources and the extensions.

No extension of a real repository was installed yet: the tests add a repository made by them, and refuse its file.
Those that need a WebView may not work, which Suwayomi does not have in macOS.

## The decoder service

It has the App Sandbox without network or access to files: the app hands it each file already open,
and gets pixels back. One request at a time may take 1 GiB of memory and a page 20 s; without the
limit in force, it decodes nothing. When a page stops the service, only that page fails.

What differs from the Linux helper, and why:

- **The limit is set again for each request.** `RLIMIT_AS` counts addresses that malloc keeps after
  they are freed; set only once, 5 of 40 large pages failed.
- **Large blocks of Rust come from `mmap`.** The malloc of macOS keeps the ones that a growing buffer
  leaves behind: 5.2 GiB after 40 pages, 28 MiB with the change.
- **Archives and images are also decoded outside the app**, because Image I/O and libarchive do not
  have the memory safety of Rust.
- **A service that stops in its first 10 s takes the rest of them to come back.** macOS imposes it,
  however the process ends. Only a file that runs out of memory gets there; the app goes on working.

Archives may be ZIP, RAR, 7z or TAR (also with gzip, bzip2 or xz), whatever the extension.
