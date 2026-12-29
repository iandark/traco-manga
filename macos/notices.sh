#!/usr/bin/env bash
# Writes the notices of what is compiled into the app for macOS: the Rust crates of PDFCore, the data
# that they embed, libarchive and xz. Those of Java are in its own folder, "legal".
# The same, for Linux, is in packaging/third-party-notices.sh.
#
# usage: notices.sh OUTPUT_FILE
set -euo pipefail

here=$(cd "$(dirname "$0")" && pwd)
root=$(dirname "$here")
build=$here/.build
. "$here/downloads.sh"
out=${1:?usage: notices.sh OUTPUT_FILE}
manifest=$here/PDFCore/Cargo.toml
command -v cargo >/dev/null || fail "Rust not found"

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

# The licenses accepted are the ones of the Linux app, for the crates of this system.
sed 's/^targets = .*/targets = ["aarch64-apple-darwin"]/' "$root/packaging/licenses/about.toml" >"$work/about.toml"
grep -q '^targets = \["aarch64-apple-darwin"\]' "$work/about.toml" || fail "about.toml has no targets"
tar -xzf "$(download "$ABOUT_URL" "$ABOUT_SHA256")" -C "$work"
"$work"/cargo-about-*/cargo-about generate --locked --fail --manifest-path "$manifest" --config "$work/about.toml" \
    --output-file "$work/crates.txt" "$root/packaging/licenses/about.hbs" 2>"$work/log" || { cat "$work/log" >&2; fail "cargo-about failed"; }
if grep -E '<(year|owner|copyright holders?|name of author)>' "$work/crates.txt"; then fail "a license without the name of its author"; fi

section() {  # TITLE FILE
    [ -s "$2" ] || fail "$2 is missing"
    printf '%s\n%s\n\n' "================================================================================" "$1"
    cat "$2"
    echo
}

cargo metadata --format-version 1 --locked --manifest-path "$manifest" >"$work/metadata.json"
{
    cat "$work/crates.txt"
    # A file that is no longer there stops here: a new version cannot drop the notice in silence.
    while IFS='|' read -r crate file what; do
        found=$(python3 -c 'import json, sys
for p in json.load(open(sys.argv[1]))["packages"]:
    if p["name"] == sys.argv[2]:
        print(p["manifest_path"].rsplit("/", 1)[0], p["version"])' "$work/metadata.json" "$crate")
        [ -n "$found" ] || fail "$crate is no longer a dependency"
        section "$what (embedded in $crate ${found##* })" "${found% *}/$file"
    done <<'DATA'
hayro-font|assets/LICENSE_FOXIT|Foxit fonts from PDFium, used for the standard PDF fonts
hayro-cmap|assets/LICENSE.txt|Adobe CMap resources, used for CJK text
hayro-interpret|assets/CGATS_LICENSE.txt|CGATS ICC profile, used for CMYK colors
DATA
    for library in "libarchive|$ARCHIVE_URL|$ARCHIVE_SHA256|COPYING" "liblzma, of XZ Utils|$XZ_URL|$XZ_SHA256|COPYING.0BSD"; do
        IFS='|' read -r title url sum file <<<"$library"
        archive=$(download "$url" "$sum")
        folder=$(basename "$url" .tar.gz)
        tar -xzf "$archive" -C "$work" "$folder/$file"
        section "$title (${folder##*-}, $url)" "$work/$folder/$file"
    done
} >"$out"
