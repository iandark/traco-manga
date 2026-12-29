#!/bin/sh
# Generates the release notes: one download button per format, and what CHANGELOG.md says of the version.
# Usage: packaging/release-notes.sh VERSION OWNER/REPO
set -eu

version="${1:?Usage: packaging/release-notes.sh VERSION OWNER/REPO}"
repo="${2:?Usage: packaging/release-notes.sh VERSION OWNER/REPO}"
base="https://github.com/$repo/releases/download/v$version"

changelog="$(dirname "$0")/../CHANGELOG.md"
news="$(awk -v heading="## [$version]" 'index($0, "## [") == 1 { inside = index($0, heading) == 1; next } inside' "$changelog")"
if [ -z "$(printf '%s' "$news" | tr -d '[:space:]')" ]; then
    echo "CHANGELOG.md has no notes for $version." >&2
    exit 1
fi

button() {
    # $1 label, $2 shields.io logo, $3 color, $4 file
    label="$(printf '%s' "$1" | sed 's/ /%20/g; s/-/--/g')"
    printf '[![%s](https://img.shields.io/badge/%s-download-%s?style=for-the-badge&logo=%s&logoColor=white)](%s/%s)' \
        "$1" "$label" "$3" "$2" "$base" "$4"
}

cat <<EOF
## Download

| Format | For | |
|---|---|---|
| Flatpak | any distribution (includes Java) | $(button Flatpak flatpak 4A86CF "traco-v$version-x86_64.flatpak") |
| AppImage | glibc 2.39+: Debian 13+, Ubuntu 24.04+, Linux Mint 22+, Fedora, openSUSE Tumbleweed, Arch (requires Java 21+) | $(button AppImage appimage 2D7EBF "traco-v$version-x86_64.AppImage") |
| Snap | Ubuntu 24.04+ (includes Java; \`sudo snap install --dangerous\`, since it is not in the Snap Store) | $(button Snap snapcraft E95420 "traco-v$version-x86_64.snap") |
| .deb | Debian 13+, Ubuntu 24.04+, Linux Mint 22+ | $(button .deb debian A81D33 "traco_${version}_amd64.deb") |
| .rpm | Fedora, openSUSE | $(button .rpm fedora 51A2DA "traco-$version-1.x86_64.rpm") |
| macOS | macOS 15+, Apple silicon (includes Java; not notarized: [how to open it](https://github.com/$repo#macos-dmg)) | $(button macOS apple 000000 "traco-v$version-macos-arm64.dmg") |
| Tarball | manual installation to \`~/.local\` | $(button Tarball linux 555555 "traco-v$version-x86_64-linux-gnu.tar.gz") |

Installation instructions in the [README](https://github.com/$repo#installation). To verify the files: [\`traco-v$version-SHA256SUMS\`]($base/traco-v$version-SHA256SUMS).

The \`-sources.tar\` files are only the source code of components that the AppImage, the Flatpak, the Snap and the app for macOS include (GTK, Java and others), as their licenses ask. They are not needed to use Traçô.

## What's new
EOF
printf '%s\n' "$news"
