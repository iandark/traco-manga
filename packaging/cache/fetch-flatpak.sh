#!/bin/sh
# Runs as root in a disposable Debian or Ubuntu container: downloads Flatpak runtimes to /flatpak,
# the folder shared/flatpak of the cache. Usage: fetch-flatpak.sh REF...
set -eu

. "$(dirname "$0")/guest.sh"
export DEBIAN_FRONTEND=noninteractive
trap 'mkdir -p /out && received > /out/received' EXIT   # for the report
cache_update
apt-get install --quiet --yes --no-install-recommends flatpak ca-certificates ostree
cache_save_packages
# One at a time, whatever the project: the lock is on the folder itself.
exec 8< /flatpak
flock 8
cache_fetch_flatpak "$@"
