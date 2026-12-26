#!/bin/sh
# Installs what the packaging scripts need on Ubuntu 24.04, as root. Used by the
# workflow and by build-local.sh. Rust comes separately.
# Usage: packaging/install-build-deps.sh linux|flatpak [--no-update]
#   --no-update  the lists of packages were just updated, by cache_update of cache/guest.sh: a second
#                update could change them after it chose the kept packages by them
set -eu

export DEBIAN_FRONTEND=noninteractive
case "${2:-}" in
    "") apt-get update --error-on=any ;;   # without it, APT only warns, and goes on with old lists
    --no-update) ;;
    *) echo "Unknown: $2. Valid: --no-update" >&2; exit 2 ;;
esac
case "${1:-}" in
    linux)
        apt-get install --yes build-essential cmake curl file git patch pkg-config meson sassc gettext \
            libgtk-4-dev libadwaita-1-dev libdrm-dev libappstream-dev libarchive-dev \
            librsvg2-common libglib2.0-bin shared-mime-info ruby ruby-dev rpm
        "$(dirname "$0")/appimage-libraries.sh" update
        gem install --no-document fpm --version 1.18.0 ;;
    flatpak)
        apt-get install --yes build-essential curl git flatpak flatpak-builder \
            openjdk-21-jdk-headless python3-aiohttp python3-tomlkit ;;
    *) echo "Usage: packaging/install-build-deps.sh linux|flatpak [--no-update]" >&2; exit 2 ;;
esac
