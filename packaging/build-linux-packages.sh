#!/bin/sh
# Builds the tarball, the DEB and the RPM from linux/target/release/traco.
# The oldest glibc and libadwaita they run on are those of the system that built
# the binary: releases use Ubuntu 24.04 (glibc 2.39, libadwaita 1.5).
set -eu

version="${1:?Usage: packaging/build-linux-packages.sh VERSION [OUTPUT_DIR]}"
out="${2:-dist}"
app_id="io.github.iandark.Traco"
root="$(CDPATH='' cd -- "$(dirname "$0")/.." && pwd)"
stage="$(mktemp -d "${TMPDIR:-/tmp}/traco-package.XXXXXX")"
trap 'rm -rf "$stage"' EXIT HUP INT TERM
umask 022

case "$out" in
    /*) ;;
    *) out="$root/$out" ;;
esac

if [ ! -x "$root/linux/target/release/traco" ]; then
    echo "Release binary missing; run cargo build --release in linux/ first." >&2
    exit 1
fi

# The same commit always gives files with the same dates.
: "${SOURCE_DATE_EPOCH:=$(git -C "$root" log -1 --format=%ct)}"
export SOURCE_DATE_EPOCH

homepage="$(sed -n 's/^homepage = "\(.*\)"/\1/p' "$root/linux/Cargo.toml")"
share="$stage/usr/share"
install -Dm755 "$root/linux/target/release/traco" "$stage/usr/bin/traco"
install -Dm644 "$root/linux/data/$app_id.desktop" "$share/applications/$app_id.desktop"
install -Dm644 "$root/linux/data/$app_id.metainfo.xml" "$share/metainfo/$app_id.metainfo.xml"
install -Dm644 -t "$share/doc/traco" "$root/LICENSE" "$root/NOTICE" "$root/packaging/licenses/copyright"
install -Dm644 "$root/CHANGELOG.md" "$share/doc/traco/CHANGELOG.md"
"$root/packaging/third-party-notices.sh" "$root/linux/target/licenses/third-party.txt"
install -Dm644 "$root/linux/target/licenses/third-party.txt" "$share/doc/traco/third-party.txt"
for icon in "$root"/linux/data/icons/hicolor/*/apps/"$app_id.png"; do
    install -Dm644 "$icon" "$share/icons/${icon#"$root/linux/data/icons/"}"
done
mkdir -p "$out"

bundle="traco-v${version}-x86_64-linux-gnu"
mkdir -p "$stage/$bundle"
cp -a "$stage/usr/bin" "$share" "$stage/$bundle/"
install -m755 "$root/linux/install-release.sh" "$stage/$bundle/install-release.sh"
tar --sort=name --owner=0 --group=0 --numeric-owner --mtime="@$SOURCE_DATE_EPOCH" \
    -C "$stage" -cf - "$bundle" | gzip -n > "$out/$bundle.tar.gz"

# package TYPE [FPM_OPTIONS]: what both formats share.
package() {
    type="$1"
    shift
    (cd "$stage" && fpm -s dir -t "$type" -n traco -v "$version" \
        --license Apache-2.0 \
        --description "Native manga reader for Linux
Reads manga, manhwa, webtoons and comics, with extensions through
Suwayomi-Server, and opens comics from disk (CBZ, CBR, CB7, CBT, PDF)." \
        --maintainer "The Traçô authors" \
        --url "$homepage" \
        --source-date-epoch-default "$SOURCE_DATE_EPOCH" \
        "$@" \
        usr/bin/traco usr/share/applications usr/share/metainfo usr/share/icons/hicolor usr/share/doc/traco)
}

package deb -a amd64 \
    --category graphics \
    --depends "libc6 (>= 2.39)" \
    --depends "libgtk-4-1 (>= 4.14)" \
    --depends "libadwaita-1-0 (>= 1.5)" \
    --depends "libarchive13t64 | libarchive13" \
    --depends "openjdk-21-jre | java21-runtime" \
    --package "$out/traco_${version}_amd64.deb"

# Fedora and openSUSE name the library packages differently, but both provide the
# sonames. Both also provide java-headless: Fedora's version has epoch 1, openSUSE's
# has none, and without the last part Fedora's older Javas would pass as 21+.
package rpm -a x86_64 --iteration 1 \
    --depends "libc.so.6(GLIBC_2.39)(64bit)" \
    --depends "gtk4 >= 4.14" \
    --depends "libadwaita >= 1.5" \
    --depends "libarchive.so.13()(64bit)" \
    --depends "(java-headless >= 1:21 or (java-headless >= 21 without java-headless >= 1:0))" \
    --package "$out/traco-${version}-1.x86_64.rpm"
