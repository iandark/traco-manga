#!/bin/sh
# Builds the Flatpak bundle. Needs flatpak-builder, rustup's toolchain, git, Python with aiohttp and
# tomlkit and, in JAVA_HOME, Ubuntu's JDK 21: the source of another one could not be found. Installs
# the GNOME SDK from Flathub for the current user, if missing.
set -eu

version="${1:?Usage: packaging/build-flatpak.sh VERSION [OUTPUT_DIR]}"
out="${2:-dist}"
app_id="io.github.iandark.Traco"
root="$(CDPATH='' cd -- "$(dirname "$0")/.." && pwd)"
sources="$root/packaging/flatpak"
work="$root/linux/target/flatpak"
flathub=https://dl.flathub.org/repo/flathub.flatpakrepo
umask 022
. "$root/packaging/cache/guest.sh"   # does nothing outside build-local.sh

case "$out" in
    /*) ;;
    *) out="$root/$out" ;;
esac
: "${JAVA_HOME:?Set JAVA_HOME to a JDK 21}"
toolchain="$(dirname "$(dirname "$(rustup which rustc)")")"

rm -rf "$work" "$sources/java-runtime"
mkdir -p "$work" "$out"

# The build has no network: Cargo's dependencies, Rust and Java go in as sources.
git init --quiet "$work/tools"
git -C "$work/tools" fetch --quiet --depth 1 https://github.com/flatpak/flatpak-builder-tools.git \
    9d86d336a39b9af38b86f114b6ce5820fe260f91
git -C "$work/tools" checkout --quiet FETCH_HEAD
python3 "$work/tools/cargo/flatpak-cargo-generator.py" "$root/linux/Cargo.lock" -o "$sources/cargo-sources.json"
tar -I 'xz -T0 -1' -cf "$sources/rust-toolchain.tar.xz" -C "$toolchain" .
"$root/packaging/third-party-notices.sh" "$sources/third-party.txt"
"$root/packaging/java-runtime.sh" "$JAVA_HOME" "$sources/java-runtime"
cp "$root/LICENSE" "$root/NOTICE" "$root/packaging/licenses/copyright" "$sources/"

flatpak remote-add --user --if-not-exists flathub "$flathub"
cache_use_flatpak "$HOME/.local/share/flatpak"
[ -z "$CACHE_DIR" ] || flatpak_only_needed
cache_restore_crates "$root/linux/Cargo.lock" "$work/state/downloads" by-sum
flatpak-builder --user --install-deps-from=flathub --force-clean --disable-rofiles-fuse \
    --state-dir="$work/state" --repo="$work/repo" "$work/build" "$sources/$app_id.json"
cache_save_crates "$root/linux/Cargo.lock" "$work/state/downloads" by-sum
# CMake modules install to /app/lib64 by default, outside Flatpak's library path;
# the app builds but does not open.
if [ -d "$work/build/files/lib64" ]; then
    echo "Files installed into /app/lib64; set -DCMAKE_INSTALL_LIBDIR=lib on the module:" >&2
    find "$work/build/files/lib64" >&2
    exit 1
fi
flatpak build-bundle --runtime-repo="$flathub" "$work/repo" "$out/traco-v${version}-x86_64.flatpak" "$app_id"
{
    "$root/packaging/java-info.sh" "$JAVA_HOME" "$work/build/files/jre"
    rustc --version
    echo "system $(. /etc/os-release && echo "$PRETTY_NAME")"
} > "$out/FLATPAK_BUILD_INFO"
cat "$out/FLATPAK_BUILD_INFO"
"$root/packaging/sources.py" java "$out/FLATPAK_BUILD_INFO" "$out/traco-v${version}-flatpak-sources.tar"
