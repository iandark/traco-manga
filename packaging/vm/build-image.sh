#!/bin/sh
# Builds the container image with QEMU and prints its name. Usage: build-image.sh [ENGINE]
set -eu

here="$(CDPATH='' cd -- "$(dirname "$0")" && pwd)"
image=localhost/traco-vm:latest
"${1:-podman}" build --quiet --tag "$image" --file "$here/Containerfile" "$here" > /dev/null
echo "$image"
