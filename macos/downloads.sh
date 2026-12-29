# What prepare.sh and release.sh download: fixed versions, with their checksums. Read by both; it needs $build.
# shellcheck shell=bash

XZ_URL=https://github.com/tukaani-project/xz/releases/download/v5.8.5/xz-5.8.5.tar.gz
XZ_SHA256=7393bd41ebac79c9817547f27b599a55db5574978f5902453f5a9e6665fec789
ARCHIVE_URL=https://github.com/libarchive/libarchive/releases/download/v3.8.12/libarchive-3.8.12.tar.gz
ARCHIVE_SHA256=6f7a14d9988277aa115ef9b6c83a4aaae8e0ff0aa5861ed1e743dbd81f4d7454
JDK=https://github.com/adoptium/temurin21-binaries/releases/download/jdk-21.0.13.1%2B2/OpenJDK21U-jdk
JDK_VERSION=21.0.13.1_2
JDK_SHA256_arm64=48067f2b7c958ed104a9d8a5749be7d25220b0a356b4d2d1bcfaab3e16ad0b14
JDK_SHA256_x86_64=1b5eff1741bb83d32e2e19aade71452bb42e40f047c01d3e178d438304c9a26d
# What the license of the Java in the app asks to publish with it: the source of this exact version.
JDK_SOURCES_URL=${JDK}-sources_$JDK_VERSION.tar.gz
JDK_SOURCES_SHA256=427e3eaec042f61c93258b5a42c86f3ddbad45a2ba95132dd4a3e3c07414bc8c
ABOUT_URL=https://github.com/EmbarkStudios/cargo-about/releases/download/0.9.3/cargo-about-0.9.3-aarch64-apple-darwin.tar.gz
ABOUT_SHA256=45520df8680978a6e7c4023ace0e3f311c73efc208cd68e5a7f4ed4822fa0349

fail() { echo "${0##*/}: $1" >&2; exit 1; }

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
