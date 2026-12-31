#!/bin/sh
# Builds the Snap. Run it as root on a disposable Ubuntu 26.04 machine, the release core26
# is made of, with snapd: snapcraft works directly on the system (--destructive-mode) and
# installs what it needs there. build-local.sh provides the machine. Nothing is sent to the
# Snap Store, only the tools and the base come from it.
#
# Refuses a system with packages for x86-64-v3, such as GitHub's runners, and does not deliver a Snap
# that does not run on every x86-64 processor: see snap_cpu.py. Prints how much memory and disk it took.
# Usage: packaging/build-snap.sh VERSION [OUTPUT_DIR]
set -eu

version="${1:?Usage: packaging/build-snap.sh VERSION [OUTPUT_DIR]}"
out="${2:-dist}"
root="$(CDPATH='' cd -- "$(dirname "$0")/.." && pwd)"
export DEBIAN_FRONTEND=noninteractive SNAPCRAFT_BUILD_ENVIRONMENT=host

case "$out" in
    /*) ;;
    *) out="$root/$out" ;;
esac
. /etc/os-release
[ "$ID $VERSION_ID" = "ubuntu 26.04" ] || { echo "Needs Ubuntu 26.04, not $PRETTY_NAME." >&2; exit 1; }

# only_baseline: APT and what is installed are of the packages for every x86-64 processor.
only_baseline() {
    variants="$(apt-config --format '%v%n' dump APT::Architecture-Variants)"
    [ -z "$variants" ] || { echo "APT is set to install packages for $variants." >&2; return 1; }
    # shellcheck disable=SC2016 # fields of dpkg-query, not variables
    installed="$(dpkg-query --show --showformat '${Package} ${Architecture-Variant}\n' | awk 'NF > 1')"
    [ -z "$installed" ] || { echo "Packages not for every x86-64 processor:" "$(echo "$installed" | head -n 5)" >&2; return 1; }
}
only_baseline || { echo "Build in the machine of build-local.sh instead." >&2; exit 1; }

. "$root/packaging/cache/guest.sh"   # keeps nothing outside build-local.sh
# The machine has already received the source and the cache by the network.
received_before="$(received)"
snap wait system seed.loaded
use_ubuntu_mirror
cache_update
cache_restore_snaps
cache_restore_crates "$root/linux/Cargo.lock" "$(cargo_crates)"
cache_restore_rust "$(sed -n 's/^  RUST_VERSION: "\(.*\)"/\1/p' "$root/.github/workflows/release.yml")"
snap install snapcraft --classic --channel=9.x/stable
mkdir -p "$out" "$root/linux/target/snap"
cd "$root"

# What the system has available, in MiB, every two seconds until the end: the most that was in use is
# the total minus the least of them. Of the whole system, without its disk cache.
while :; do awk '/^MemAvailable/{ print int($2 / 1024) }' /proc/meminfo; sleep 2; done > /run/memory-available &
sampler=$!
disk_before="$(df --output=used -m / | tail -n 1)"
finish() {
    code=$?
    kill "$sampler" 2> /dev/null || true
    total="$(awk '/^MemTotal/{ print int($2 / 1024) }' /proc/meminfo)"
    echo "metric: guest: $(nproc) processors, $total MiB of memory, at most $((total - $(sort -n /run/memory-available | head -n 1))) in use, sampled every 2 s"
    echo "metric: guest: disk: $(($(df --output=used -m / | tail -n 1) - disk_before)) MiB more in use than at the start, $(df --output=avail -m / | tail -n 1) free"
    [ "$code" = 0 ] || cp -r /root/.local/state/snapcraft/log "$out/snapcraft-log" || true   # there may be none yet
}
trap finish EXIT
# snapcraft only writes inside the project.
file="linux/target/snap/traco-v$version-x86_64.snap"
snapcraft pack --destructive-mode --verbosity=verbose --output "$file"

# On emulated processors, with the platforms that the build has just installed and the server that the
# app downloads, in the version and with the sum that are in the app.
only_baseline
# shellcheck disable=SC2046 # list of package names
apt-get install --yes --no-install-recommends $(packaging/snap_cpu.py tools)
url="$(sed -n 's/^    url: "\(https.*Suwayomi-Server.*\)",/\1/p' linux/src/server.rs)"
sum="$(grep -A 3 -F "$url" linux/src/server.rs | sed -n 's/^    sha256: "\(.*\)",/\1/p')"
server="$root/linux/target/snap/$(basename "$url")"
cache_get "$sum" "$server" || curl --fail --silent --show-error --location --retry 3 --output "$server" "$url"
echo "$sum  $server" | sha256sum --check
cache_put "$sum" "$server"
unsquashfs -quiet -no-progress -dest linux/target/snap/unpacked "$file"
packaging/snap_cpu.py inspect linux/target/snap/unpacked
packaging/snap_cpu.py emulate linux/target/snap/unpacked --server "$server"
cp "$file" "$out/"

# The pieces that are not in the repository, and so may change from one build to the next.
{
    snap list
    dpkg-query --show openjdk-21-jdk-headless libarchive13t64
    echo "architecture-variant amd64"   # only_baseline has just confirmed it
    echo "processors-tested $(packaging/snap_cpu.py processors)"
    packaging/java-info.sh /usr/lib/jvm/java-21-openjdk-amd64 linux/target/snap/unpacked/jre
    rustc --version
    for module in gtk4 libadwaita-1; do
        printf '%s %s\n' "$module" "$(PKG_CONFIG_PATH=/snap/gnome-core26-sdk/current/usr/lib/x86_64-linux-gnu/pkgconfig \
            pkg-config --modversion "$module" 2> /dev/null || echo unknown)"
    done
} > "$out/SNAP_BUILD_INFO"
cat "$out/SNAP_BUILD_INFO"
packaging/sources.py java "$out/SNAP_BUILD_INFO" "$out/traco-v$version-snap-sources.tar"

echo "Downloaded: $((($(received) - received_before) / 1000000)) MB"
cache_save_packages
cache_save_snaps
cache_save_crates "$root/linux/Cargo.lock" "$(cargo_crates)"
