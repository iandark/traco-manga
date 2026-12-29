# Proofs of concept for macOS

Throwaway code that answers the technical questions of the macOS version. It is not the app, and
goes away when the real project covers the same checks. Measured on 2026-12-29 on a MacBook M1 Pro
(16 GB, 120 Hz), macOS 27.3.1, Xcode 27.3, Rust 1.100.1. Not tested on other versions or on Intel.

| Question | Answer |
| --- | --- |
| `pdf`: Core Graphics or hayro? | **hayro.** Core Graphics shows a blank page, without an error, for two malicious files; hayro was faster on every page that both drew |
| `decoder`: can an XPC service keep the guarantees of the Linux helper? | **Yes**, and without network or access to files, with the three rules below |
| `webtoon`: does AppKit scroll long pages well? | **Yes**, at 120 Hz without lost frames, if the images are `IOSurface` |

## Rules found

- `RLIMIT_AS` must be set again before each request, from the addresses in use at that moment. Set
  only once, 5 of 40 large pages failed.
- Rust blocks of 1 MiB or more must come from `mmap`. The malloc of macOS keeps the ones that a
  growing buffer leaves behind: 5.2 GiB after 40 pages, 28 MiB with the change.
- Abort must end the process with `_exit`: otherwise each malicious file makes a crash report.
- Images shown as `CGImage` are copied when they appear: 5 to 62 lost frames per run and up to
  680 MiB, against none and up to 288 MiB with `IOSurface`.

## Running

`WORK` is any temporary directory. Nothing is installed.

```sh
swiftc -O pdf/render-cg.swift -o "$WORK/render-cg"
CARGO_TARGET_DIR="$WORK/target" cargo build --release --manifest-path pdf/hayro/Cargo.toml
python3 pdf/compare.py "$WORK/render-cg" "$WORK/target/release/render-hayro" "$WORK/pdf"

# Needs a 24-megapixel JPEG at $WORK/pdf/big.jpg
decoder/run.sh "$WORK/decoder" "$WORK/pdf"

swiftc -O -swift-version 5 webtoon/main.swift -o "$WORK/webtoon"
"$WORK/webtoon" "$WORK" surface wide
```

The PDF corpus comes from `packaging/release-test`, which is only read.

## Known limits

- A JPEG whose header lies about its size is drawn wrong, without an error, by both PDF engines.
- The scrolling test measures the main thread and the memory of the app, not the window server.
- libarchive, extraction to disk and cancellation were not tested here.
