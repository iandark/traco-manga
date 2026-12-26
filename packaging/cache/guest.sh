# shellcheck shell=sh
# Reuses downloads of earlier runs, inside a disposable container or virtual machine. To be
# sourced; see README.md. Only downloads: nothing installed, compiled or configured by an
# earlier run ever gets here.
#
#   CACHE_DIR  what the host keeps, read-only. Empty: every function does nothing, and
#              everything is downloaded.
#   CACHE_NEW  where to leave what was downloaded now, for the host to keep
: "${CACHE_DIR:=}" "${CACHE_NEW:=/out/cache}"
# What cache_update did, for cache_save_packages, which may run in another shell.
: "${CACHE_STATE:=/run/cache-state}"

# Packages depend on the distribution, its version and the architecture. A rolling one has
# no versions. Mint's image says that it is Ubuntu.
cache_system() {
    (
        . /etc/os-release
        case "$ID" in arch|opensuse-tumbleweed) VERSION_ID=rolling ;; esac
        ! grep -qs packages.linuxmint.com /etc/apt/sources.list.d/* || ID=linuxmint
        echo "$ID-${VERSION_ID:-unknown}-$(uname -m)"
    )
}

# The configured repositories, in a few characters: their indexes are kept apart from those of another
# configuration. Mirrors of the same repository, which have the same signed indexes, are not told
# apart: neither UBUNTU_MIRROR nor Pacman's list of mirrors counts.
cache_sources() {
    {
        cat /etc/apt/sources.list /etc/apt/sources.list.d/*.list /etc/apt/sources.list.d/*.sources || true
        grep -hE '^ *(\[|baseurl|metalink|mirrorlist|enabled|gpgkey|Server|SigLevel)' \
            /etc/yum.repos.d/*.repo /etc/zypp/repos.d/*.repo /etc/pacman.conf
    } 2> /dev/null | grep -vE '^ *(#|$)' \
        | sed -E "s#${UBUNTU_MIRROR:-http://archive.ubuntu.com/ubuntu}/?#UBUNTU#g; s#http://(archive|security)\.ubuntu\.com/ubuntu/?#UBUNTU#g" \
        | sha256sum | cut -c1-12
}

# cache_list FOLDER: size, date and path of what is worth keeping there. Not the incomplete
# downloads nor what the package managers generate from the rest.
cache_list() {
    [ ! -d "$1" ] || (cd "$1" && find . -type f ! -path '*/partial/*' ! -path '*/solv/*' ! -name lock ! -name '*.lock' \
        ! -name '*.part' ! -name '*.solv*' -printf '%s %Ts %p\n' | LC_ALL=C sort)
}

# Sets what depends on the package manager: "packages" and "indexes", where it keeps them, and
# "unchecked", when it would install a damaged package, or refuse it forever. DNF and Zypper
# compare them with the index and download them again.
cache_manager() {
    packages="" indexes="" unchecked=""
    if command -v apt-get > /dev/null; then
        packages=/var/cache/apt/archives indexes=/var/lib/apt/lists unchecked=yes
    elif command -v dnf > /dev/null; then
        packages=/var/cache/libdnf5 indexes=/var/cache/libdnf5
    elif command -v zypper > /dev/null; then
        packages=/var/cache/zypp/packages indexes=/var/cache/zypp/raw
    elif command -v pacman > /dev/null; then
        packages=/var/cache/pacman/pkg indexes=/var/lib/pacman/sync unchecked=yes
    fi
}

# DNF keeps both in the same folder, with the packages in REPOSITORY/packages.
cache_list_indexes() { cache_list "$1" | grep -v /packages/ || true; }
cache_list_packages() { cache_list "$1" | if [ "$packages" = "$indexes" ]; then grep /packages/ || true; else cat; fi; }

# Updates the indexes: takes the kept ones, lets the package manager ask for what changed and check
# the signatures, and only then takes the packages that these indexes list. Fails if any
# repository could not be updated: APT would only warn, and go on with the old list of versions.
cache_update() {
    cache_manager
    cache_restore_indexes
    case "$packages" in
        *apt*) apt-get update --error-on=any ;;
        *dnf*) dnf -y --refresh makecache ;;   # whatever their age
        *zypp*) zypper --non-interactive refresh ;;
        *pacman*) pacman -Sy --noconfirm ;;
    esac || return 1
    [ -n "$CACHE_DIR" ] || return 0
    : > "$CACHE_STATE/updated"
    cache_restore_packages
}

# Damaged indexes are left out, and the package manager downloads them.
cache_restore_indexes() {
    [ -n "$CACHE_DIR" ] || return 0
    rm -rf "$CACHE_STATE" && mkdir -p "$CACHE_STATE" && cache_sources > "$CACHE_STATE/sources"
    case "$packages" in
        *apt*) rm -f /etc/apt/apt.conf.d/docker-clean ;;   # deletes the packages once installed
        *dnf*) mkdir -p /etc/dnf/libdnf5.conf.d && printf '[main]\nkeepcache=True\n' > /etc/dnf/libdnf5.conf.d/keep.conf ;;
        *zypp*) zypper --quiet modifyrepo --keep-packages --all ;;
    esac
    kept="$CACHE_DIR/packages/$(cache_system)/indexes-$(cat "$CACHE_STATE/sources").tar"
    [ -n "$indexes" ] && [ -f "$kept" ] || return 0
    # A copy, because another run may replace the kept one while this one reads it.
    if cp "$kept" "$CACHE_STATE/indexes.tar" && cache_unpack "$CACHE_STATE/indexes.tar" "$indexes.kept"; then
        # Instead of the ones of the image, never over them: the package manager would find the new
        # list of versions, take it as current, and use the old packages left next to it.
        rm -rf "${indexes:?}" && mv "$indexes.kept" "$indexes" && : > "$CACHE_STATE/restored"
    else
        echo "cache: $kept is damaged; the indexes will be downloaded" >&2
        rm -rf "$indexes.kept"
    fi
    rm -f "$CACHE_STATE/indexes.tar"
}

# cache_names < NAMES: without the "./" at the beginning, and sorted. Fails if one is repeated, leaves
# the folder or is not written in the simplest way, which would hide a repeated one.
cache_names() {
    found="$(sed 's|^\./||' | LC_ALL=C sort)"
    ! printf '%s\n' "$found" | grep -qE '(^|/)\.{0,2}(/|$)' || return 1
    [ -z "$(printf '%s\n' "$found" | uniq -d)" ] || return 1
    printf '%s\n' "$found"
}

# cache_unpack TAR FOLDER: fails unless it has only files, with paths inside the folder, and their names
# are, one by one, the ones in its own list of sums, ".sums", with the same content.
cache_unpack() {
    types="$(tar -tvf "$1" 2> /dev/null)" && names="$(tar -tf "$1" 2> /dev/null)" || return 1
    ! printf '%s\n' "$types" | grep -qv '^-' || return 1
    names="$(printf '%s\n' "$names" | cache_names)" || return 1
    rm -rf "$2" && mkdir -p "$2" && tar -C "$2" --no-same-owner -xf "$1" || return 1
    [ -s "$2/.sums" ] && ! grep -qvE '^[0-9a-f]{64}  .' "$2/.sums" || return 1
    listed="$({ echo .sums; cut -c67- "$2/.sums"; } | cache_names)" && [ "$names" = "$listed" ] || return 1
    (cd "$2" && sha256sum --check --strict --status .sums) 2> /dev/null || return 1
    rm "$2/.sums"
}

# "SHA256 FILE" of each package in the updated indexes, with the name it has in the folder of packages.
# shellcheck disable=SC2016 # $(FILENAME) is a field of APT, not a command
cache_index_sums() {
    case "$packages" in
        *apt*) apt-get indextargets --format '$(FILENAME)' 'Created-By: Packages' | while read -r file; do
                /usr/lib/apt/apt-helper cat-file "$file"
                echo
            done | awk '/^Package: /{ name = $2 } /^Version: /{ version = $2 } /^Architecture: /{ arch = $2 } /^SHA256: /{ sum = $2 }
                /^$/ { if (sum) { gsub(":", "%3a", version); print sum, name "_" version "_" arch ".deb" }; sum = "" }' ;;
        *pacman*) for file in "$indexes"/*.db; do tar -xOf "$file" --wildcards '*/desc'; done \
            | awk '/^%/{ field = $0; next } field == "%FILENAME%" && $0 { name = $0 } field == "%SHA256SUM%" && $0 { print $0, name }' ;;
    esac
}

cache_restore_packages() {
    kept="$CACHE_DIR/packages/$(cache_system)"
    mkdir -p "$packages"
    [ -d "$kept$packages" ] || return 0
    if [ -z "$unchecked" ]; then
        cp -r --preserve=timestamps "$kept$packages/." "$packages/"
        return
    fi
    # Only what the indexes list with this same sum, so not a package of another repository with the
    # same name; two repositories that differ on one leave it out. Pacman's signatures are not in
    # the indexes: they follow their package. Then, a copy of them, and only what matches its sum in the
    # copy: another run may replace the kept file at any moment, even with one of another repository.
    # sha256sum quotes a name with ":", as in Arch.
    cache_index_sums > "$CACHE_STATE/listed"
    cat "$kept"/sums/* > "$CACHE_STATE/sums" 2> /dev/null || return 0
    awk '
        FILENAME == ARGV[1] { if (!($2 in listed)) listed[$2] = $1; else if (listed[$2] != $1) listed[$2] = "ambiguous"; next }
        { name = $2; sub(/^\.\//, "", name); sum[name] = $1; line[name] = $0 }
        END { for (name in line) {
            package = name; sub(/\.sig$/, "", package)
            if (package in listed && package in sum && listed[package] == sum[package]) print line[name]
        } }' "$CACHE_STATE/listed" "$CACHE_STATE/sums" > "$CACHE_STATE/wanted"
    rm -rf "$packages.kept" && mkdir "$packages.kept" || return 1
    # What cannot be copied is downloaded, like what does not match.
    (cd "$kept$packages" && cut -c67- "$CACHE_STATE/wanted" | tr '\n' '\0' \
        | xargs -0 -r cp --preserve=timestamps -t "$packages.kept") || true
    (cd "$packages.kept" && sha256sum --check "$CACHE_STATE/wanted" 2> /dev/null | sed -n 's/: OK$//p' \
        | sed "s|^'\(.*\)'\$|\1|" | tr '\n' '\0' | xargs -0 -r mv -t "$packages")
    rm -rf "$packages.kept"
    cache_list_packages "$packages" > "$CACHE_STATE/packages"   # to tell them from the ones downloaded now
}

# At the end: what was not there, or changed. Nothing after an update that failed: its indexes may
# be of two moments.
cache_save_packages() {
    [ -n "$CACHE_DIR" ] && [ -f "$CACHE_STATE/updated" ] || return 0
    cache_manager
    kept="$CACHE_DIR/packages/$(cache_system)"
    new="$CACHE_NEW/packages/$(cache_system)"
    lists="$(mktemp -d)"
    mkdir -p "$new$packages" "$new/sums"
    # In one file with their sums, replaced in one step, to never mix those of two environments.
    archive="indexes-$(cat "$CACHE_STATE/sources").tar"
    cache_list_indexes "$indexes" | cut -d' ' -f3- > "$lists/indexes"
    (cd "$indexes" && tr '\n' '\0' < "$lists/indexes" | xargs -0 -r sha256sum) > "$lists/.sums"
    if [ ! -f "$CACHE_STATE/restored" ] || [ "$(tar -xOf "$kept/$archive" .sums | sha256sum)" != "$(sha256sum < "$lists/.sums")" ]; then
        if tar -cf "$new/$archive.part" -C "$lists" .sums -C "$indexes" --files-from="$lists/indexes"; then
            mv "$new/$archive.part" "$new/$archive"
        else
            rm -f "$new/$archive.part"
        fi
    fi
    cache_list_packages "$packages" > "$lists/now"
    # Of those that we check, one that was kept but left out is new: the good one takes its place.
    if [ -z "$unchecked" ]; then
        cache_list_packages "$kept$packages"
    elif [ -f "$CACHE_STATE/packages" ]; then
        cat "$CACHE_STATE/packages"
    fi > "$lists/before"
    LC_ALL=C comm -23 "$lists/now" "$lists/before" | cut -d' ' -f3- | tr '\n' '\0' > "$lists/new"
    (cd "$packages" && xargs -0 -r cp --preserve=timestamps --parents -t "$new$packages" < "$lists/new"
        [ -z "$unchecked" ] || xargs -0 -r sh -c 'for f; do sha256sum "$f" > "$0/${f#./}"; done' "$new/sums" < "$lists/new")
    rm -r "$lists"
}

# Optional, for whoever has a faster mirror nearby: UBUNTU_MIRROR=http://HOST/ubuntu. The
# signatures checked are the same.
use_ubuntu_mirror() {
    [ -z "${UBUNTU_MIRROR:-}" ] || grep -rlsE '//(archive|security)\.ubuntu\.com/ubuntu' /etc/apt/sources.list /etc/apt/sources.list.d \
        | xargs -r sed -i -E "s|http://(archive\|security)\.ubuntu\.com/ubuntu/?|$UBUNTU_MIRROR|g"
}

# Bytes received by this container or machine.
received() { cat /sys/class/net/[!l]*/statistics/rx_bytes | awk '{ total += $1 } END { print total + 0 }'; }

# snapd has its own store of downloads, by the SHA3-384 of the content. It still asks the Snap
# Store which revision is current, and checks its signature. But it does not download a damaged
# file again, so those are left out.
cache_restore_snaps() {
    [ -d "$CACHE_DIR/snaps" ] || return 0
    # snapd deletes all but a few files of its cache, except those with another link.
    install -d -m 700 /var/lib/snapd/cache /var/lib/snapd/kept
    for file in "$CACHE_DIR"/snaps/*; do
        [ "$(openssl dgst -sha3-384 -r "$file" | cut -d' ' -f1)" != "$(basename "$file")" ] \
            || { install -m 600 -t /var/lib/snapd/kept "$file" && ln -f "/var/lib/snapd/kept/$(basename "$file")" /var/lib/snapd/cache/; }
    done
}

cache_save_snaps() {
    [ -n "$CACHE_DIR" ] || return 0
    mkdir -p "$CACHE_NEW/snaps"
    for file in /var/lib/snapd/cache/*; do
        [ ! -f "$file" ] || cmp -s "$file" "$CACHE_DIR/snaps/$(basename "$file")" || cp "$file" "$CACHE_NEW/snaps/"
    done
}

# cache_use_flatpak INSTALLATION: takes the runtimes that cache_fetch_flatpak left as OSTree's
# parent repository, where it looks before downloading. Flathub still says which commit is
# current and signs it. Run it after adding the remote, which creates the repository.
cache_use_flatpak() {
    [ -d "$CACHE_DIR/flatpak/repo/objects" ] || return 0
    # 48 hours, not the 24 of cache_fetch_flatpak: a check that was still valid when this run began. It
    # is the age now that counts, so one of up to 48 hours is accepted in any case.
    [ -n "$(find "$CACHE_DIR/flatpak/checked" -size +0 -mmin -2880 2> /dev/null)" ] \
        || { echo "cache: the kept Flatpak runtimes have no recent successful check; downloading instead" >&2; return 0; }
    ! grep -q '^parent=' "$1/repo/config" || return 0
    config="$(sed "s|^\[core\]|&\nparent=$CACHE_DIR/flatpak/repo|" "$1/repo/config")"
    echo "$config" > "$1/repo/config"   # keeps the owner
}

# With each runtime, Flatpak also installs its translations to every language and the driver of the
# host's NVIDIA card, which a container sees in /sys: 60% of the space, and nothing here uses them.
# To be run after adding the remote, by who will install.
flatpak_only_needed() {
    flatpak config --user --set languages en
    export FLATPAK_GL_DRIVERS=default
}

# cache_check_flatpak REPOSITORY: reads everything, without changing it. 1: it ended and named damaged or
# missing objects, which can be downloaded again, and nothing else. 2: anything else, such as an
# interruption, a failure without a message or one that is not known: nothing may be deleted for it.
cache_check_flatpak() {
    code=0
    said="$(LC_ALL=C ostree fsck --repo="$1" --quiet --all 2>&1)" || code=$?
    [ "$code" != 0 ] || return 0
    said="$(printf '%s\n' "$said" | grep -v '^fsck objects')"
    printf '%s\n' "ostree fsck: code $code" "$said" | head -n 20 >&2
    [ "$code" = 1 ] || return 2
    # The last one is all that is left of missing objects found by an earlier check.
    damage='Corrupted [a-z]+ object|Object missing|No such metadata object|partial commits from fsck-detected corruption$'
    # These come with the others, but prove nothing: OSTree also says "corruption" of a file it cannot open.
    ! printf '%s\n' "$said" | grep -qvE "$damage|^\$|^Marking commit as partial|partial commits not verified\$|^error: Repository corruption encountered\$" || return 2
    printf '%s\n' "$said" | grep -qE "$damage" || return 2
    return 1
}

# cache_fetch_flatpak REF...: downloads the runtimes, or what changed in them, to /flatpak, without
# installing them. One at a time: see README.md.
# OSTree does not check what it has when it installs from there. Reading everything takes a while,
# so only when the last check is more than 24 hours old. "checked" has the date of the last check, only
# if it succeeded; without it, cache_use_flatpak does not use the repository.
cache_fetch_flatpak() {
    export FLATPAK_USER_DIR="${CACHE_FLATPAK:-/flatpak}"
    flatpak remote-add --user --if-not-exists flathub https://dl.flathub.org/repo/flathub.flatpakrepo || return 1
    flatpak_only_needed || return 1
    damaged=
    if [ -z "$(find "$FLATPAK_USER_DIR/checked" -size +0 -mmin -1440 2> /dev/null)" ]; then
        rm -f "$FLATPAK_USER_DIR/checked"
        found=0
        cache_check_flatpak "$FLATPAK_USER_DIR/repo" || found=$?
        case "$found" in
            0) date > "$FLATPAK_USER_DIR/checked" ;;
            1) echo "cache: replacing the damaged objects of the Flatpak runtimes" >&2
                damaged=yes
                # Its code also says that it found them.
                ostree fsck --repo="$FLATPAK_USER_DIR/repo" --quiet --all --delete > /dev/null 2>&1 || true
                # Those of the other runtimes too, or it would never be whole again.
                for ref in $(ostree refs --repo="$FLATPAK_USER_DIR/repo" | sed -n 's|^flathub:runtime/||p'); do
                    flatpak install --user --noninteractive --no-deploy flathub "runtime/$ref" || true
                done ;;
            *) echo "cache: could not check the Flatpak runtimes; not using them" >&2; return 1 ;;
        esac
    fi
    for ref in "$@"; do
        flatpak install --user --noninteractive --no-deploy flathub "runtime/$ref" || return 1
    done
    [ -n "$damaged" ] || return 0
    cache_check_flatpak "$FLATPAK_USER_DIR/repo" \
        || { echo "cache: the Flatpak runtimes are still damaged, or could not be checked; not using them" >&2; return 1; }
    date > "$FLATPAK_USER_DIR/checked"
}

# cache_get SHA256 FILE: a kept download, if it is there and intact.
cache_get() {
    kept="$CACHE_DIR/downloads/$1/$(basename "$2")"
    [ -n "$CACHE_DIR" ] && [ -f "$kept" ] && echo "$1  $kept" | sha256sum --check --status && cp "$kept" "$2"
}

# cache_put SHA256 FILE [NAME]: keeps a download that matches its sum.
cache_put() {
    name="${3:-$(basename "$2")}"
    [ -n "$CACHE_DIR" ] || return 0
    echo "$1  $CACHE_DIR/downloads/$1/$name" | sha256sum --check --status 2> /dev/null && return 0
    echo "$1  $2" | sha256sum --check --status || return 0
    mkdir -p "$CACHE_NEW/downloads/$1" && cp "$2" "$CACHE_NEW/downloads/$1/$name"
}

# crates CARGO_LOCK: the SHA-256 and the file name of each dependency.
crates() {
    awk -F'"' '/^name = /{ name = $2 } /^version = /{ version = $2 } /^checksum = /{ print $2, name "-" version ".crate" }' "$1"
}

# cache_restore_crates CARGO_LOCK FOLDER [by-sum]: to where Cargo keeps them or, by sum, to the
# downloads of flatpak-builder. Whatever is missing, they download.
cache_restore_crates() {
    [ -d "$CACHE_DIR/downloads" ] || return 0
    mkdir -p "$2"
    crates "$1" | while read -r sum file; do
        [ -f "$CACHE_DIR/downloads/$sum/$file" ] || continue
        [ -z "${3:-}" ] || mkdir -p "$2/$sum"
        cache_get "$sum" "$2/${3:+$sum/}$file" || true
    done
}

cache_save_crates() {
    [ -n "$CACHE_DIR" ] || return 0
    crates "$1" | while read -r sum file; do
        [ ! -f "$2/${3:+$sum/}$file" ] || cache_put "$sum" "$2/${3:+$sum/}$file"
    done
}

# Where Cargo keeps the files of crates.io.
cargo_crates() { echo "${CARGO_HOME:-$HOME/.cargo}/registry/cache/index.crates.io-1949cf8c6b5b557f"; }

# cache_restore_rust VERSION: the toolchain, to the folder where rustup looks for an interrupted
# download. rustup checks it, and downloads whatever is missing.
cache_restore_rust() {
    [ -n "$CACHE_DIR" ] || return 0
    downloads="${RUSTUP_HOME:-$HOME/.rustup}/downloads"
    mkdir -p "$downloads"
    curl --fail --silent --show-error --location "https://static.rust-lang.org/dist/channel-rust-$1.toml" \
        | awk -F'"' '/^\[/{ wanted = /^\[pkg\.(cargo|rustc|rust-std)\.target\.x86_64-unknown-linux-gnu\]/ }
            wanted && /^xz_url/{ url = $2 } wanted && /^xz_hash/{ print $2, url }' \
        | while read -r sum url; do
            cache_get "$sum" "$downloads/$sum" || curl --fail --silent --show-error --location --output "$downloads/$sum" "$url" || continue
            cache_put "$sum" "$downloads/$sum"
        done || true
}
