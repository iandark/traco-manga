# Traçô for macOS

Native app in Swift, in development: it reads local files; the server comes next. Requires macOS 15.
Tested only on macOS 27.3 with Apple silicon; for Intel, it compiles and was not run.

## Building

Needs Xcode 27, Rust and Python 3.11 or later.

```sh
./prepare.sh                # static libraries and test files, in .build/; again when they change
xcodebuild -project Traco.xcodeproj -scheme Traco -destination 'platform=macOS' test
```

After `prepare.sh`, the project also opens and runs in Xcode. For both processors: `./prepare.sh arm64
x86_64`, and `ARCHS="arm64 x86_64" ONLY_ACTIVE_ARCH=NO` in `xcodebuild`.

## Parts

| Folder | What it has |
| --- | --- |
| `Traco` | The app, in SwiftUI. `DecoderClient.swift` talks to the service |
| `Traco/Reading` | The reader. `Reader.swift` has the page, the images and the keys; the canvases, in AppKit, show them |
| `Decoder` | The XPC service, the only process that opens files from outside |
| `DecoderCore` | Archives (libarchive), images (Image I/O), PDF (hayro) and the limits. Also compiled in the tests |
| `PDFCore` | hayro behind a C interface, in Rust: the renderer and version of the Linux app |
| `Shared` | What the app and the service agree on, and which files are pages |
| `TracoTests` | Tests. `make_corpus.py` writes the files that they open, from those of `packaging/release-test` |

The rules come from the Linux app and are tested with the same cases: `src/book.rs`, `src/pdf.rs` and
the pages of `src/reader.rs`. A change in one must be made in the other.

## The reader

The keys are those of the Linux app: arrows, `H` `L` `A` `D` `J` `K` `S` `W`, `Space`, `Page Up`, `Page Down`,
`Backspace`, `Home`, `End`, `M` (mode), `Z` (fit), `F` (full screen), `Tab` (page bar) and `Esc`. With `⌘`: `O`
opens, `1` `2` `3` choose the mode, `+` and `-` change the width of the webtoon.

What differs from Linux:

- **The options are in the toolbar of the window**, which stays, and hides only in full screen. The bar with the
  page slider hides by itself.
- **A trackpad gesture turns one page.** In a page larger than the screen it only scrolls, and the next
  gesture turns. Pinching changes the width of the webtoon, and the place in the page is kept.
- **A double click makes it full screen only in the center**, so that fast clicks on the sides just turn pages.
- **The reason why a page failed stays over it**, instead of a notice that goes away.
- **An image opened alone does not open its folder**: the sandbox gives access only to what was chosen. Open
  the folder to read all of it.
- **The theme follows the system**, until changed in the settings.

The texts are in `Localizable.xcstrings`, in English, Portuguese and Spanish; the ones that Linux also has are equal.

Measured on 2026-12-29 on a MacBook M1 Pro, optimized, with a CBZ of 384 MB and 120 pages: first page in 0.4 s
(not optimized), one lost frame in 1918 scrolling at up to 4000 points per second at 120 Hz, no CPU while still,
and memory peaks of at most 210 MB, adding the app and the service.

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
