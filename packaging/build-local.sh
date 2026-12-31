#!/bin/bash
# Builds the six formats: five like the release workflow, in disposable Ubuntu 24.04
# containers, and the Snap in a disposable Ubuntu 26.04 virtual machine. Uses the last commit,
# never uncommitted changes, so that the files match a known source; SOURCE_COMMIT in the
# output says which. Needs rootless Podman and, for the Snap, /dev/kvm.
# Usage: packaging/build-local.sh [--no-cache] [OUTPUT_DIR [linux|flatpak|snap]...]
#   (default: dist, ignored by Git, and everything; linux: tarball, DEB, RPM and AppImage)
#
#   BUILD_TEST_ROOT  folder with the downloads of earlier builds, shared with other projects;
#                    see packaging/cache/README.md. Without it, or with --no-cache, everything
#                    is downloaded. What was compiled is never reused.
#   BUILD_MEMORY     MiB that all the builds together may use, which decides how many run at
#                    the same time. Default: the free memory, minus a part for the system. The
#                    Snap's virtual machine is refused where it cannot fit, unless this is set.
#   SNAP_MEMORY      MiB of the Snap's virtual machine, 8192 by default. What the build takes grows
#                    with the processors: with 2, 5120 are enough. See docs/SNAP.md.
#
# The output folder is reserved with a lock on the folder itself, which leaves no file. The
# system releases it when this script and its containers end, however they end. If only the
# script is killed (SIGKILL), its containers go on, and so does the lock: see `podman ps`.
set -euo pipefail

root="$(CDPATH='' cd -- "$(dirname "$0")/.." && pwd)"
cache="${BUILD_TEST_ROOT:-}"
[ "${1:-}" != --no-cache ] || { cache=; shift; }
out="${1:-$root/dist}"
[ $# -eq 0 ] || shift
[ $# -gt 0 ] || set -- linux flatpak snap
for kind in "$@"; do
    case "$kind" in
        linux|flatpak) ;;
        snap) [ -w /dev/kvm ] || { echo "The Snap needs /dev/kvm; to build only the others: $0 $out linux flatpak" >&2; exit 1; } ;;
        *) echo "Unknown: $kind. Valid: linux, flatpak, snap" >&2; exit 2 ;;
    esac
done
# The memory each one is limited to, in MiB. One starts when it fits, or when nothing else is running.
machine="${SNAP_MEMORY:-8192}"
[[ "$machine" =~ ^[1-9][0-9]{0,6}$ ]] || { echo "SNAP_MEMORY must be a number of MiB: $machine" >&2; exit 2; }
declare -A memory=([linux]=4096 [flatpak]=4096 [snap]=$((machine + 1024)))   # QEMU itself also takes some
read -r total free reserve < <(awk '/^MemTotal/{ total = $2 / 1024 } /^MemAvailable/{ free = $2 / 1024 }
    END { reserve = total / 8; if (reserve < 2048) reserve = 2048; printf "%d %d %d\n", total, free, reserve }' \
    "${MEMINFO:-/proc/meminfo}")   # MEMINFO: for the tests
left="${BUILD_MEMORY:-$((free - reserve))}"
if [ -z "${BUILD_MEMORY:-}" ] && [[ " $* " == *" snap "* ]] \
    && { [ "${memory[snap]}" -gt "$free" ] || [ "${memory[snap]}" -gt $((total - reserve)) ]; }; then
    echo "The Snap's virtual machine needs ${memory[snap]} MiB of memory; this computer has $total, $free of them free, and" \
        "$reserve are for the system. Free some, build only the others ($0 $out linux flatpak) or set BUILD_MEMORY to try anyway." >&2
    exit 1
fi
if [ -n "$(git -C "$root" status --porcelain)" ]; then
    echo "There are uncommitted changes; commit them first, or the files would not match any source." >&2
    exit 1
fi
mkdir -p "$out"
out="$(CDPATH='' cd -- "$out" && pwd)"
exec 9< "$out"
flock --nonblock 9 || { echo "$out is in use by another build." >&2; exit 1; }
if [ -n "$(ls -A "$out")" ]; then
    echo "$out is not empty; remove it or choose another folder." >&2
    exit 1
fi

temporary="${TMPDIR:-/tmp}"
if [ -n "$cache" ]; then
    mkdir -p "$cache/shared" "$cache/workspaces"
    cache="$(CDPATH='' cd -- "$cache" && pwd)"
    temporary="$cache/workspaces"   # in the same file system as shared/, for keep() to be atomic
    exec 8< "$cache/shared"         # whoever cleans it needs this lock for itself
    flock --shared 8
fi
work="$(mktemp -d "$temporary/traco-build.XXXXXX")"
declare -A running=()   # kind of each process
cleanup() {   # never changes the exit code
    [ ${#running[@]} -eq 0 ] || kill "${!running[@]}" 2> /dev/null || true   # still downloading the image
    for id in "$work"/*.id; do
        [ ! -s "$id" ] || podman rm --force --time 0 --ignore --cidfile "$id" > /dev/null || true
    done
    rm -rf "$work"
}
trap cleanup EXIT
trap 'exit 129' HUP
trap 'exit 130' INT
trap 'exit 143' TERM
commit="$(git -C "$root" rev-parse HEAD)"
date="$(git -C "$root" log -1 --format=%ct "$commit")"
mkdir "$work/in"
git -C "$root" archive --output "$work/in/source.tar" "$commit"
version="$(sed -n 's/^version = "\(.*\)"/\1/p' "$root/linux/Cargo.toml" | head -n 1)"
rust="$(sed -n 's/^  RUST_VERSION: "\(.*\)"/\1/p' "$root/.github/workflows/release.yml")"

cat > "$work/in/build.sh" <<'CONTAINER'
set -eu
mkdir /src && tar -xf /work/source.tar -C /src
. /src/packaging/cache/guest.sh
use_ubuntu_mirror
cache_update
/src/packaging/install-build-deps.sh "$KIND" --no-update
[ "$KIND" != flatpak ] || apt-get install --yes dbus ostree
useradd --create-home builder
if [ -n "$CACHE_DIR" ]; then
    cache_save_packages
    chown -R builder: "$CACHE_NEW"
    if [ "$KIND" = flatpak ]; then
        manifest="$(ls /src/packaging/flatpak/*.json)"
        field() { sed -n "s/^  \"$1\": \"\(.*\)\",/\1/p" "$manifest"; }
        # One at a time, whatever the project: the lock is on the folder itself.
        ( flock 8
          cache_fetch_flatpak "$(field runtime)/x86_64/$(field runtime-version)" "$(field sdk)/x86_64/$(field runtime-version)" ) 8< /flatpak \
            || echo "The Flatpak runtimes could not be prepared; the build downloads what is missing"
    fi
fi
chown -R builder: /src
cat > /build-as-user.sh <<'USER'
set -eu
cd /src
. packaging/cache/guest.sh
cache_restore_rust "$RUST"
curl -sSf https://sh.rustup.rs | sh -s -- -y --profile minimal --default-toolchain "$RUST"
. "$HOME/.cargo/env"
cache_restore_crates linux/Cargo.lock "$(cargo_crates)"
if [ "$KIND" = flatpak ]; then
    JAVA_HOME=/usr/lib/jvm/java-21-openjdk-amd64 dbus-run-session -- packaging/build-flatpak.sh "$VERSION" dist
else
    cargo build --release --locked --manifest-path linux/Cargo.toml
    packaging/build-linux-packages.sh "$VERSION" dist
    packaging/build-appimage.sh "$VERSION" dist
fi
cache_save_crates linux/Cargo.lock "$(cargo_crates)"
USER
runuser -u builder -- env HOME=/home/builder CACHE_DIR="$CACHE_DIR" CACHE_NEW="$CACHE_NEW" sh /build-as-user.sh
cp /src/dist/* /out/
[ -z "$CACHE_DIR" ] || cp -r --preserve=timestamps "$CACHE_NEW/." /new/
echo "Downloaded: $(($(received) / 1000000)) MB"
CONTAINER

# start KIND PODMAN_RUN_ARGUMENTS: in the background, with its name before each line. The first
# process of a container ignores the signals podman passes on: only cleanup() stops it.
start() {
    local kind="$1"
    shift
    podman run --rm --cidfile "$work/$kind.id" "$@" > >(exec sed -u "s/^/$kind: /") 2>&1 &
    running[$!]="$kind"
}

# Cache for a build: read-only, plus a folder of its own for what is new.
declare -a mounts
cache_mounts() {
    mounts=(--env CACHE_DIR= --env UBUNTU_MIRROR="${UBUNTU_MIRROR:-}")
    [ -n "$cache" ] || return 0
    mkdir -p "$work/new-$1"
    mounts=(--env CACHE_DIR=/cache --env UBUNTU_MIRROR="${UBUNTU_MIRROR:-}" --volume "$cache/shared:/cache:ro")
    [ "$1" = snap ] || mounts+=(--env CACHE_NEW=/tmp/cache --volume "$work/new-$1:/new")
    if [ "$1" = flatpak ]; then
        mkdir -p "$cache/shared/flatpak"
        mounts+=(--volume "$cache/shared/flatpak:/flatpak")
    fi
}

# build KIND [PODMAN_OPTIONS]
build() {
    cache_mounts "$1"
    start "$1" --memory 4g --env KIND="$1" --env VERSION="$version" --env RUST="$rust" \
        --env SOURCE_DATE_EPOCH="$date" "${mounts[@]}" \
        --volume "$work/in:/work:ro" --volume "$out:/out" --security-opt label=disable "${@:2}" \
        docker.io/library/ubuntu:24.04 sh /work/build.sh
}

# snapcraft and the platform it builds with are Snaps, and snapd does not run in a container.
build_snap() {
    cat > "$work/in/build-snap.sh" <<'MACHINE'
set -eu
mkdir /src && tar -xf /work/source.tar -C /src
exec /src/packaging/build-snap.sh "$VERSION" /out
MACHINE
    local image copied kept
    image="$("$root/packaging/vm/build-image.sh")"
    cache_mounts snap
    # The machine gets a copy of what is in VM_COPY: only what it can use.
    copied=/work
    for kept in "$cache"/shared/{packages/ubuntu-26.04-x86_64,snaps,downloads}; do
        [ -z "$cache" ] || [ ! -d "$kept" ] || copied="$copied /cache/${kept#"$cache/shared/"}"
    done
    start snap --memory "${memory[snap]}m" --device /dev/kvm --http-proxy=false "${mounts[@]}" \
        --env VERSION="$version" --env SOURCE_DATE_EPOCH="$date" \
        --env VM_RELEASE=26.04 --env VM_CPUS="$(nproc)" --env VM_MEMORY="$machine" --env VM_COPY="$copied" \
        --env VM_ENV="VERSION SOURCE_DATE_EPOCH CACHE_DIR UBUNTU_MIRROR" \
        --volume traco-vm-images:/images --volume "$work/in:/work:ro" --volume "$out:/out" --security-opt label=disable \
        "$image" sh /work/build-snap.sh
}

# keep KIND: moves its new downloads to the cache, each one in a single step.
keep() {
    [ -n "$cache" ] || return 0
    local file
    (cd "$work/new-$1" && find . -type f -print0 | while IFS= read -r -d '' file; do
        chmod 644 "$file"
        mkdir -p "$cache/shared/$(dirname "$file")"
        mv -f "$file" "$cache/shared/$file"
    done)
}

# Waits for one to end. If it failed, so does everything.
finish_one() {
    local code=0 ended kind
    wait -n -p ended "${!running[@]}" || code=$?
    kind="${running[$ended]}"
    unset "running[$ended]"
    [ "$code" = 0 ] || { echo "The $kind build failed." >&2; exit "$code"; }
    left=$((left + memory[$kind]))
    if [ "$kind" = snap ]; then
        echo "system $(cat "$out/vm-image")" >> "$out/SNAP_BUILD_INFO"
        rm "$out/vm-image"
        [ ! -d "$out/cache" ] || mv "$out/cache"/* "$work/new-snap/"
        rm -rf "$out/cache"
    fi
    keep "$kind"
    echo "Finished: $kind, in $((SECONDS / 60)) min $((SECONDS % 60)) s from the start"
}

for kind in "$@"; do
    while [ ${#running[@]} -gt 0 ] && [ "$left" -lt "${memory[$kind]}" ]; do finish_one; done
    left=$((left - memory[$kind]))
    case "$kind" in
        linux) build linux ;;
        # flatpak-builder creates its own sandbox inside the container.
        flatpak) build flatpak --security-opt seccomp=unconfined --security-opt unmask=ALL ;;
        snap) build_snap ;;
    esac
done
while [ ${#running[@]} -gt 0 ]; do finish_one; done
(cd "$out" && sha256sum -- traco* > "traco-v$version-SHA256SUMS")
echo "$commit" > "$out/SOURCE_COMMIT"
echo "Built $commit in $out"
