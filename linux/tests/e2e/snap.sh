#!/bin/sh
# Runs run.py with the Snap, installed with strict confinement in a disposable virtual
# machine (packaging/vm). Usage: linux/tests/e2e/snap.sh SNAP OUTPUT_DIR [SCENARIOS]
#   VM_RELEASE: Ubuntu release, 26.04 by default
set -eu

root="$(CDPATH='' cd -- "$(dirname "$0")/../../.." && pwd)"
snap="$(realpath -- "${1:?Usage: linux/tests/e2e/snap.sh SNAP OUTPUT_DIR [SCENARIOS]}")"
out="${2:?Usage: linux/tests/e2e/snap.sh SNAP OUTPUT_DIR [SCENARIOS]}"
shift 2
mkdir -p "$out"
out="$(CDPATH='' cd -- "$out" && pwd)"
work="$(mktemp -d "${TMPDIR:-/tmp}/traco-e2e-snap.XXXXXX")"
trap 'rm -rf "$work"' EXIT HUP INT TERM

cat > "$work/machine.sh" <<'MACHINE'
set -eu
export DEBIAN_FRONTEND=noninteractive
chmod 755 /work
snap wait system seed.loaded
apt-get update -qq
apt-get install -y -qq xvfb xdotool imagemagick at-spi2-core python3-gi gir1.2-atspi-2.0 \
    openjdk-21-jre-headless curl > /dev/null
snap install --dangerous /work/traco.snap
useradd -m -u 1000 tester
loginctl enable-linger tester
for _ in $(seq 120); do [ ! -S /run/user/1000/bus ] || break; sleep 0.5; done
if [ ! -S /run/user/1000/bus ]; then
    systemctl status --no-pager user@1000.service >&2 || true
    echo "e2e: the user's session bus did not start in 60 s" >&2
    exit 1
fi
cat > /work/user.sh <<'USER'
set -eu
cd
# The server the app pins, checked against the size and sum it has in linux/src/server.rs.
url="$(sed -n 's/^ *url: "\(https.*\)",$/\1/p' /src/linux/src/server.rs)"
sum="$(sed -n 's/^ *sha256: "\(.*\)",$/\1/p' /src/linux/src/server.rs)"
curl --fail --silent --show-error --location --retry 3 --connect-timeout 30 --speed-limit 10000 --speed-time 60 --output server.jar "$url"
echo "$sum  server.jar" | sha256sum --check
mkdir -p files results
snap run --shell traco-manga -c true   # creates the Snap's folders
# TMPDIR: the Snap has a /tmp of its own; the comics must be in the user's folder.
TMPDIR="$HOME/files" python3 /src/linux/tests/e2e/run.py --jar server.jar --bin /snap/bin/traco-manga --output results "$@"
USER
code=0
runuser -u tester -- env -i HOME=/home/tester USER=tester PATH=/usr/bin:/bin:/snap/bin \
    XDG_RUNTIME_DIR=/run/user/1000 DBUS_SESSION_BUS_ADDRESS=unix:path=/run/user/1000/bus \
    sh /work/user.sh "$@" || code=$?
# run.py writes report.md last: without it there is nothing to approve.
if ! cp -r /home/tester/results/. /out/ || [ ! -s /out/report.md ]; then
    echo "e2e: no complete results (run.py ended with code $code); what was left is in the output folder" >&2
    [ "$code" != 0 ] || code=1
fi
exit "$code"
MACHINE
cp "$snap" "$work/traco.snap"
[ $# -eq 0 ] || set -- --only "$@"
image="$("$root/packaging/vm/build-image.sh")"
podman run --rm --device /dev/kvm --memory 5g --security-opt label=disable --http-proxy=false \
    --volume traco-vm-images:/images --volume "$work:/work:ro" --volume "$out:/out" \
    --volume "$root/linux/tests:/src/linux/tests:ro" --volume "$root/packaging:/src/packaging:ro" --volume "$root/linux/src:/src/linux/src:ro" \
    --env VM_RELEASE="${VM_RELEASE:-26.04}" --env VM_CPUS=4 --env VM_COPY="/work /src" \
    "$image" sh /work/machine.sh "$@"
