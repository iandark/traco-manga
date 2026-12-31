#!/bin/sh
# The Ubuntu libraries that go inside the AppImage come from the system that builds it, and nobody
# updates them after that. GitHub's runners come with old ones already installed, which
# "apt-get install" of the packages that use them does not touch.
#
#   appimage-libraries.sh update          as root, before the build: updates the packages of the
#                                         reviewed libraries (packaging/licenses/appimage-libraries.tsv),
#                                         and only them and what they require
#   appimage-libraries.sh check APPIMAGE [LIST]
#                                         after it: every library in the file is the one of an
#                                         installed package, in the newest version of the repositories.
#                                         LIST gets the name and the SHA-256 of each one, with its source
#                                         package and version, for sources.py
#
# The policy: the version that Ubuntu offers for this release at the time of the build, security
# updates included. No version is written here; the lists must be from a recent `apt-get update`.
set -eu
export LC_ALL=C

root="$(CDPATH='' cd -- "$(dirname "$0")/.." && pwd)"
fail() { echo "appimage-libraries: $*" >&2; exit 1; }

# Without these, the newest version known would not be the newest there is.
# shellcheck source=/dev/null
. "${OS_RELEASE:-/etc/os-release}"   # OS_RELEASE: for the tests
# shellcheck disable=SC2016 # fields of APT, not variables
suites="$(apt-get indextargets --format '$(SUITE)' 'Created-By: Packages' 'Origin: Ubuntu')"
for suite in "$VERSION_CODENAME-updates" "$VERSION_CODENAME-security"; do
    printf '%s\n' "$suites" | grep -qx "$suite" || fail "APT has no list of $suite"
done

# newest PACKAGE: the version that APT would install.
newest() { apt-cache policy "$1" | sed -n 's/^  Candidate: //p' | head -n 1; }
installed() { dpkg-query --show --showformat '${Version}' "$1"; }
build_id() { readelf --notes "$1" 2> /dev/null | sed -n 's/^ *Build ID: //p' | head -n 1; }

case "${1:-}" in
    update)
        # Those not installed are left out: the build brings them, new, if it needs them.
        # shellcheck disable=SC2046 # one pattern per library
        packages="$(dpkg-query --search $(grep -v '^#' "$root/packaging/licenses/appimage-libraries.tsv" \
            | cut -f1 | sed 's|.*|*/&.so.*|') 2> /dev/null | sed -n 's/^\([^ ,]*:amd64\): .*/\1/p' | sort -u)"
        [ -n "$packages" ] || { echo "None of the libraries of the AppImage is installed yet"; exit 0; }
        # shellcheck disable=SC2086 # list of package names
        old="$(apt-cache policy $packages | awk '/^[^ ]/ { name = $1; sub(/:$/, "", name) }
            /^  Installed: / { installed = $2 } /^  Candidate: / { if ($2 != installed) print name }')"
        [ -n "$old" ] || { echo "The libraries of the AppImage are up to date"; exit 0; }
        # shellcheck disable=SC2086
        DEBIAN_FRONTEND=noninteractive apt-get install --yes --only-upgrade $old ;;
    check)
        appimage="$(readlink -f "${2:?Usage: appimage-libraries.sh check APPIMAGE}")"
        work="$(mktemp -d)"
        trap 'rm -rf "$work"' EXIT
        (cd "$work" && "$appimage" --appimage-extract > /dev/null) || fail "could not extract $appimage"
        list="${3:-/dev/null}"
        : > "$list"
        built="$root/linux/target/appimage/prefix/lib"   # GTK, libadwaita and libtiff, by build-appimage.sh
        checked=0 problems=0
        problem() { echo "$*" >&2; problems=$((problems + 1)); }
        for library in "$work"/squashfs-root/usr/lib/*.so*; do
            { [ -f "$library" ] && [ ! -L "$library" ]; } || continue
            name="$(basename "$library")"
            id="$(build_id "$library")"
            [ -n "$id" ] || { problem "$name: no Build ID, so its origin is unknown"; continue; }
            if [ -e "$built/$name" ]; then
                [ "$(build_id "$built/$name")" = "$id" ] || problem "$name: not the one that this build made"
                printf '%s\t%s\tcompiled\t-\n' "$name" "$(sha256sum < "$library" | cut -d' ' -f1)" >> "$list"
                continue
            fi
            # Its content, and not only its name, is of the installed package.
            package=""
            for found in $(dpkg-query --search "*/$name" 2> /dev/null | sed -n 's/^\([^ ,]*:amd64\): \(.*\)/\1|\2/p'); do
                [ "$(build_id "${found#*|}")" != "$id" ] || package="${found%%|*}"
            done
            [ -n "$package" ] || { problem "$name: not from any installed package"; continue; }
            version="$(installed "$package")" wanted="$(newest "$package")"
            [ -n "$wanted" ] && [ "$wanted" != "(none)" ] || { problem "$name: APT does not know $package"; continue; }
            dpkg --compare-versions "$version" ge "$wanted" || problem "$name: $package $version, but Ubuntu has $wanted"
            echo "$name $package $version"
            # shellcheck disable=SC2016 # fields of dpkg-query, not variables
            printf '%s\t%s\t%s\n' "$name" "$(sha256sum < "$library" | cut -d' ' -f1)" \
                "$(dpkg-query --show --showformat '${source:Package}\t${source:Version}' "$package")" >> "$list"
            checked=$((checked + 1))
        done
        [ "$checked" -gt 0 ] || fail "no Ubuntu library in $appimage"
        [ "$problems" = 0 ] || fail "$problems outdated or unknown libraries in $appimage"
        echo "$checked Ubuntu libraries in the AppImage, all in the newest version" ;;
    *) echo "Usage: packaging/appimage-libraries.sh update | check APPIMAGE" >&2; exit 2 ;;
esac
