#!/usr/bin/env bash
# Prepares what the Xcode project needs: static libraries of the decoder, the Java that the app includes
# and the files of the tests. Run it once, and again when something here, in PDFCore/ or in
# Config/Java.entitlements changes.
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

. "$here/downloads.sh"

command -v cargo >/dev/null || fail "Rust not found: install it from https://rustup.rs and open another terminal"
for tool in python3 xcrun; do command -v "$tool" >/dev/null || fail "$tool not found"; done
python3 -c 'import sys; sys.exit(sys.version_info < (3, 11))' || fail "python3 is older than 3.11"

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

# Unpacks the JDK for this architecture.
jdk() {  # ARCH
    local arch=$1 dir=$build/$1/jdk sum=JDK_SHA256_$1 file
    file=$(download "${JDK}_${arch/arm64/aarch64}_mac_hotspot_$JDK_VERSION.tar.gz" "${!sum}")
    rm -rf "$dir"
    mkdir -p "$dir"
    tar -xf "$file" -C "$dir" --strip-components 3
}

# The Java that goes in the app, made as the one of the Linux packages (packaging/java-runtime.sh), and
# without the programs that the server does not run. Signed here because Xcode does not sign
# what is inside a folder of resources: only Java gets the exceptions that it needs.
java() {  # ARCH
    local arch=$1 output=$build/java/$1
    rm -rf "$output"
    "$build/$(uname -m)/jdk/bin/jlink" --module-path "$build/$arch/jdk/jmods" --add-modules ALL-MODULE-PATH \
        --strip-debug --no-man-pages --no-header-files --compress=zip-6 --output "$output" >"$build/$arch/jlink.log" 2>&1 ||
        { tail -30 "$build/$arch/jlink.log" >&2; fail "jlink failed"; }
    find "$output/bin" -type f ! -name java -delete
    find "$output" -type f \( -name '*.dylib' -o -name jspawnhelper \) -exec codesign --force --sign - --options runtime {} + 2>/dev/null
    codesign --force --sign - --options runtime --entitlements "$here/Config/Java.entitlements" "$output/bin/java" 2>/dev/null
}

xz=$(download "$XZ_URL" "$XZ_SHA256")
archive=$(download "$ARCHIVE_URL" "$ARCHIVE_SHA256")

jdk "$(uname -m)"
mkdir -p "$build/java"

for arch in "${@:-$(uname -m)}"; do
    case $arch in
        arm64) target=aarch64-apple-darwin ;;
        x86_64) target=x86_64-apple-darwin ;;
        *) fail "unknown architecture: $arch" ;;
    esac
    echo "$arch: PDFCore, xz, libarchive and Java"
    [ "$arch" = "$(uname -m)" ] || jdk "$arch"
    java "$arch"
    # Without the folders of who builds it in the messages of the library.
    RUSTFLAGS="--remap-path-prefix=$HOME=/build --remap-path-prefix=$here=/build/macos" cargo build --release --locked --quiet --manifest-path "$here/PDFCore/Cargo.toml" --target "$target" \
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

rm -rf "$build"/*/jdk

echo "test files"
python3 -B "$here/TracoTests/make_corpus.py" "$build/corpus"
# The server of the Linux app, for the tests: the app itself downloads it on the first use.
source=$here/../linux/src/server.rs
url=$(grep -oE 'https://github.com/Suwayomi/[^"]+\.jar' "$source" | head -1)
jar=$(download "$url" "$(grep -oE '\b[0-9a-f]{64}\b' "$source" | head -1)")
mkdir -p "$build/corpus/server"
cp -cf "$jar" "$build/corpus/server/${url##*/}" 2>/dev/null || cp -f "$jar" "$build/corpus/server/${url##*/}"
