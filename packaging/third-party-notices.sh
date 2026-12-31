#!/bin/sh
# Writes the licenses of the Rust crates compiled into the app, from linux/Cargo.lock.
set -eu

out="${1:?Usage: packaging/third-party-notices.sh OUTPUT_FILE}"
root="$(CDPATH='' cd -- "$(dirname "$0")/.." && pwd)"
tool="cargo-about-0.9.3-x86_64-unknown-linux-musl"
work="$root/linux/target/licenses"

mkdir -p "$work" "$(dirname "$out")"
"$root/packaging/download.sh" "https://github.com/EmbarkStudios/cargo-about/releases/download/0.9.3/$tool.tar.gz" \
    3ad1e94ea1e63d69d1961f4fb15ccbbe9575d906111f96d2cb4dce6df48f71b4 "$work/$tool.tar.gz"
# Outside the project: cargo-about looks for licenses in its folder too and, where there is no Git to
# say that target/ is ignored, as in the build of the Snap, it would take its own for one of Traçô.
unpacked="$(mktemp -d)"
trap 'rm -rf "$unpacked"' EXIT
tar -xzf "$work/$tool.tar.gz" -C "$unpacked"
"$unpacked/$tool/cargo-about" generate --locked --fail --manifest-path "$root/linux/Cargo.toml" \
    --config "$root/packaging/licenses/about.toml" --output-file "$out" "$root/packaging/licenses/about.hbs"

# Data that crates embed under a license of its own, which cargo-about does not see in
# their Cargo.toml: crate, file with the license, what the data is. A file that is no
# longer there stops the build, so a new version cannot drop the notice silently.
embedded="
hayro-font assets/LICENSE_FOXIT Foxit fonts from PDFium, used for the standard PDF fonts
hayro-cmap assets/LICENSE.txt Adobe CMap resources, used for CJK text
hayro-interpret assets/CGATS_LICENSE.txt CGATS ICC profile, used for CMYK colors
"
metadata="$work/metadata.json"
cargo metadata --format-version 1 --locked --manifest-path "$root/linux/Cargo.toml" > "$metadata"
printf '%s\n' "$embedded" | while read -r crate file what; do
    [ -n "$crate" ] || continue
    dir="$(python3 -c 'import json, sys
for p in json.load(open(sys.argv[1]))["packages"]:
    if p["name"] == sys.argv[2]:
        print(p["manifest_path"].rsplit("/", 1)[0], p["version"])' "$metadata" "$crate")"
    [ -n "$dir" ] || { echo "$crate is no longer a dependency; update $0." >&2; exit 1; }
    version="${dir##* }"
    license="${dir% *}/$file"
    [ -f "$license" ] || { echo "$license is missing; check the data $crate embeds." >&2; exit 1; }
    {
        echo "================================================================================"
        echo "$what (embedded in $crate $version)"
        echo
        cat "$license"
        echo
    } >> "$out"
done
