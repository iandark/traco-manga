# Traçô for macOS

Native app in Swift, in development: it opens no window with books yet. Requires macOS 15.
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
| `Traco` | The app. `Reading/Book.swift` opens files and folders; `DecoderClient.swift` talks to the service |
| `Decoder` | The XPC service, the only process that opens files from outside |
| `DecoderCore` | Archives (libarchive), images (Image I/O), PDF (hayro) and the limits. Also compiled in the tests |
| `PDFCore` | hayro behind a C interface, in Rust: the renderer and version of the Linux app |
| `Shared` | What the app and the service agree on, and which files are pages |
| `TracoTests` | Tests. `make_corpus.py` writes the files that they open, from those of `packaging/release-test` |

The rules come from the Linux app and are tested with the same cases: `src/book.rs`, `src/pdf.rs` and
the pages of `src/reader.rs`. A change in one must be made in the other.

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
