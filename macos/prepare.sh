#!/usr/bin/env bash
# Prepares what the Xcode project needs: static libraries of the decoder and the files of the tests.
# Run it once, and again when something here or in PDFCore/ changes.
#
# usage: prepare.sh [arm64|x86_64 ...]     (default: the processor of this Mac)
#
# Needs Xcode, Rust and Python 3.11 or later. The sources have a fixed version and checksum; with
# BUILD_TEST_ROOT set, they are kept in its shared/downloads and not downloaded again.
set -euo pipefail

here=$(cd "$(dirname "$0")" && pwd)
build=$here/.build
export MACOSX_DEPLOYMENT_TARGET=15.0
jobs=$(sysctl -n hw.logicalcpu)

XZ_URL=https://github.com/tukaani-project/xz/releases/download/v5.8.5/xz-5.8.5.tar.gz
XZ_SHA256=7393bd41ebac79c9817547f27b599a55db5574978f5902453f5a9e6665fec789
ARCHIVE_URL=https://github.com/libarchive/libarchive/releases/download/v3.8.12/libarchive-3.8.12.tar.gz
ARCHIVE_SHA256=6f7a14d9988277aa115ef9b6c83a4aaae8e0ff0aa5861ed1e743dbd81f4d7454

fail() { echo "prepare.sh: $1" >&2; exit 1; }
command -v cargo >/dev/null || fail "Rust not found: install it from https://rustup.rs and open another terminal"
for tool in python3 xcrun; do command -v "$tool" >/dev/null || fail "$tool not found"; done
python3 -c 'import sys; sys.exit(sys.version_info < (3, 11))' || fail "python3 is older than 3.11"

matches() { [ "$(shasum -a 256 "$1" | cut -d' ' -f1)" = "$2" ]; }

# Prints the path of the file with this checksum, downloading it if needed.
download() {  # URL SHA256
    local dir=${BUILD_TEST_ROOT:+$BUILD_TEST_ROOT/shared/downloads}
    dir=${dir:-$build/downloads}
    local file=$dir/$2 partial
    if ! { [ -f "$file" ] && matches "$file" "$2"; }; then
        mkdir -p "$dir"
        partial=$(mktemp "$dir/.partial.XXXXXX")
        curl --proto '=https' --tlsv1.2 -fsSL --retry 3 -o "$partial" "$1" || { rm -f "$partial"; fail "could not download $1"; }
        matches "$partial" "$2" || { rm -f "$partial"; fail "wrong checksum: $1"; }
        mv "$partial" "$file"
    fi
    echo "$file"
}

# Builds a static library, reading only: no programs, no writing features, no other libraries.
compile() {  # ARCH NAME ARCHIVE CONFIGURE_OPTION...
    local arch=$1 name=$2 source=$3 dir=$build/$1/$2
    shift 3
    rm -rf "$dir"
    mkdir -p "$dir"
    tar -xf "$source" -C "$dir" --strip-components 1
    (
        cd "$dir"
        export CC="xcrun clang -arch $arch" CFLAGS="-O2 -fstack-protector-strong -D_FORTIFY_SOURCE=2"
        ./configure --host="${arch/arm64/aarch64}-apple-darwin" --prefix="$build/$arch" --disable-shared --enable-static "$@"
        make -j"$jobs" install
    ) >"$dir.log" 2>&1 || { tail -30 "$dir.log" >&2; fail "$name failed; see $dir.log"; }
    rm -rf "$dir"
}

xz=$(download "$XZ_URL" "$XZ_SHA256")
archive=$(download "$ARCHIVE_URL" "$ARCHIVE_SHA256")

for arch in "${@:-$(uname -m)}"; do
    case $arch in
        arm64) target=aarch64-apple-darwin ;;
        x86_64) target=x86_64-apple-darwin ;;
        *) fail "unknown architecture: $arch" ;;
    esac
    echo "$arch: PDFCore, xz and libarchive"
    cargo build --release --locked --quiet --manifest-path "$here/PDFCore/Cargo.toml" --target "$target" \
        --target-dir "$build/cargo" &
    rust=$!
    compile "$arch" xz "$xz" --disable-xz --disable-xzdec --disable-lzmadec --disable-lzmainfo --disable-lzma-links \
        --disable-scripts --disable-doc --disable-nls --disable-encoders
    CPPFLAGS="-I$build/$arch/include" LDFLAGS="-L$build/$arch/lib" \
        compile "$arch" libarchive "$archive" --disable-bsdtar --disable-bsdcat --disable-bsdcpio --disable-bsdunzip \
        --disable-acl --disable-xattr --without-xml2 --without-expat --without-openssl --without-zstd --without-lz4 \
        --without-libb2
    wait "$rust" || fail "PDFCore failed"
    cp "$build/cargo/$target/release/libpdf_core.a" "$build/$arch/lib/"
done

echo "test files"
python3 -B "$here/TracoTests/make_corpus.py" "$build/corpus"
