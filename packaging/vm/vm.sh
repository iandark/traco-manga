#!/bin/bash
# Runs a command as root in a disposable Ubuntu virtual machine. Runs inside the container
# of the Containerfile, which holds QEMU: the host only needs Podman and /dev/kvm. For what
# containers cannot do, such as snapd and its confinement.
#
# Usage: vm.sh COMMAND [ARGS]
#   VM_RELEASE   Ubuntu release, such as 26.04
#   VM_COPY      paths of the container copied to the same place in the machine
#   VM_ENV       names of the variables passed on to the command
#   VM_CPUS, VM_MEMORY (MiB), VM_DISK
#   VM_TIMEOUT   seconds the command may take, one hour by default; 0: the caller limits it
# Mount a volume in /images to keep the downloaded system images. What the command leaves
# in /out is copied to the container's /out, also when it fails.
#
# Exit code: the command's; 124 if it took too long; 125 if the machine did not get ready,
# or if the command succeeded but /out could not be copied.
set -euo pipefail

: "${VM_RELEASE:?}" "${VM_COPY:=}" "${VM_ENV:=}" "${VM_CPUS:=2}" "${VM_MEMORY:=4096}" "${VM_DISK:=30G}" "${VM_TIMEOUT:=3600}"
state=/run/vm
mkdir -p "$state" /images /out
[ -w /dev/kvm ] || { echo "vm: /dev/kvm is not available" >&2; exit 125; }

# The current image of the release, checked against the sums Ubuntu publishes next to it.
# Downloaded once, even with several machines starting together.
name="ubuntu-$VM_RELEASE-server-cloudimg-amd64.img"
base="https://cloud-images.ubuntu.com/releases/$VM_RELEASE/release"
# Gives up on a connection that stalls, not on a slow one.
fetch() { curl --fail --silent --show-error --location --retry 3 --connect-timeout 30 --speed-limit 10000 --speed-time 60 "$@"; }
sum="$(fetch "$base/SHA256SUMS" | awk -v n="$name" '{ sub(/^\*/, "", $2) } $2 == n { print $1 }')"
[ -n "$sum" ] || { echo "vm: no checksum for $name" >&2; exit 125; }
image="/images/$sum.img"
(
    flock --timeout 1800 9 || { echo "vm: another machine is still downloading the image" >&2; exit 125; }
    [ -f "$image" ] && exit 0
    fetch --output "$image.part" "$base/$name"
    echo "$sum  $image.part" | sha256sum --check
    mv "$image.part" "$image"
) 9> /images/lock
echo "vm: $name sha256:$sum"
echo "$name sha256:$sum" > /out/vm-image

qemu-img create -q -f qcow2 -F qcow2 -b "$image" "$state/disk.qcow2" "$VM_DISK"
ssh-keygen -q -t ed25519 -N '' -f "$state/key"
cat > "$state/user-data" <<CONF
#cloud-config
disable_root: false
users:
  - name: root
    lock_passwd: true
    ssh_authorized_keys: ["$(cat "$state/key.pub")"]
CONF
echo "instance-id: vm" > "$state/meta-data"
cloud-localds "$state/seed.img" "$state/user-data" "$state/meta-data"

qemu-system-x86_64 -enable-kvm -cpu host -smp "$VM_CPUS" -m "$VM_MEMORY" \
    -drive "file=$state/disk.qcow2,if=virtio,cache=unsafe,discard=unmap" \
    -drive "file=$state/seed.img,if=virtio,format=raw" \
    -nic user,model=virtio-net-pci,hostfwd=tcp:127.0.0.1:2222-:22 -device virtio-rng-pci \
    -display none -serial "file:$state/console.log" -daemonize -pidfile "$state/pid"

options=(-i "$state/key" -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null
    -o LogLevel=ERROR -o ServerAliveInterval=15 -o ConnectTimeout=5)
# vm SECONDS COMMAND: runs it in the machine; 124 if it takes longer. 0: no limit.
vm() { timeout --kill-after=10 "$1" ssh "${options[@]}" -p 2222 root@127.0.0.1 "${@:2}"; }
give_up() { tail -n 50 "$state/console.log" >&2 || true; echo "vm: $*" >&2; exit 125; }
for i in $(seq 90); do
    vm 15 true 2> /dev/null && break
    [ "$i" -lt 90 ] || give_up "did not start"
    sleep 1
done
code=0
vm 300 'cloud-init status --wait > /dev/null' || code=$?
if [ "$code" != 0 ]; then
    vm 30 'cloud-init status --long; tail -n 50 /var/log/cloud-init-output.log; grep -E "WARN|ERROR|CRITICAL" /var/log/cloud-init.log | tail -n 20' >&2 || true
    give_up "cloud-init did not finish well (code $code)"
fi
vm 30 'mkdir -p /out && uname -r' || give_up "could not prepare the machine"

for path in $VM_COPY; do
    tar -C / -cf - "${path#/}" | vm 600 'tar -C / --no-same-owner -xf -' || give_up "could not copy $path to the machine"
done
command="$(for v in $VM_ENV; do printf 'export %s=%q; ' "$v" "${!v-}"; done; printf '%q ' "$@")"
# As a service: what the command leaves running stops with it, instead of keeping ssh waiting.
vm "$VM_TIMEOUT" "systemd-run --unit=vm-command --pipe --wait --collect --quiet --setenv=HOME=/root bash -c $(printf %q "$command")" < /dev/null || code=$?
if [ "$code" = 124 ] && [ "$VM_TIMEOUT" != 0 ]; then
    echo "vm: the command did not end in $VM_TIMEOUT s" >&2
    # Or it would go on writing to /out during the copy.
    vm 120 'systemctl stop vm-command' || true
fi
echo "metric: machine: $VM_CPUS processors and $VM_MEMORY MiB; container: at most $(($(cat /sys/fs/cgroup/memory.peak 2> /dev/null || echo 0) / 1048576))" \
    "MiB (cgroup, with disk cache; 0: unknown); disk of the machine: $(du -m "$state/disk.qcow2" 2> /dev/null | cut -f1) MiB"
# The command's own failure matters more than this one, but without /out there is no success.
if ! vm 600 'tar -C /out -cf - .' | tar -C /out --no-same-owner -xf -; then
    echo "vm: could not copy /out from the machine; what is there is incomplete" >&2
    [ "$code" != 0 ] || code=125
fi
exit "$code"
