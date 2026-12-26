#!/bin/sh
# Leaves out the APT repositories that GitHub adds to its runners and nothing here uses.
# `apt-get update --error-on=any` fails if any repository does, so each one that is not needed
# is one more reason to fail; the ones in use stay, with their signatures checked.
#
# Only Microsoft's: none of the 266 packages that the builds installed in Actions on 2026-12-22,
# nor of the 124 that the Snap asks for, is in its lists for Ubuntu 24.04 and 26.04. A file is only
# left out if every line of it was understood and is of that repository. Otherwise it stays as it
# is and this fails, for somebody to look.
#
# Only for a GitHub Actions runner, which is thrown away. As root:
#   sudo --preserve-env=GITHUB_ACTIONS packaging/ci-apt-sources.sh
set -eu

[ "${GITHUB_ACTIONS:-}" = true ] || { echo "Only for a GitHub Actions runner; nothing was changed." >&2; exit 1; }
folder="${APT_SOURCES:-/etc/apt/sources.list.d}"   # APT_SOURCES: for the tests

# other_list FILE, other_sources FILE: what is not a repository of Microsoft, in each of the two formats
# of sources.list(5); nothing if all of it is. Fail if there is no repository.
other_list() {
    awk '
        { sub(/#.*/, "") } !NF { next }
        !sub(/^[ \t]*deb(-src)?[ \t]+/, "") { print "line " NR; next }
        { sub(/^\[[^]]*\][ \t]*/, ""); found = 1 }   # options
        $1 !~ /^https:\/\/packages\.microsoft\.com\/[^ \t]*$/ || NF < 2 { print ($1 == "" ? "line " NR : $1) }
        END { exit !found }' "$1"
}
other_sources() {
    awk '
        # The end of a stanza: a line without anything. A comment is not one.
        function close_stanza() { if (fields && !uris) print "a stanza without URIs"; fields = uris = 0; field = "" }
        /^#/ { next }
        /^[ \t]*$/ { close_stanza(); next }
        /^[ \t]/ { if (field == "") { print "line " NR; next }; value = $0 }
        /^[^ \t]/ {
            if (!match($0, /^[A-Za-z][A-Za-z0-9-]*:/)) { print "line " NR; next }
            field = tolower(substr($0, 1, RLENGTH - 1)); value = substr($0, RLENGTH + 1); fields++
        }
        field == "uris" {
            count = split(value, uri, /[ \t]+/)
            for (i = 1; i <= count; i++) if (uri[i] != "") {
                uris++; found = 1
                if (uri[i] !~ /^https:\/\/packages\.microsoft\.com\/[^ \t]*$/) print uri[i]
            }
        }
        END { close_stanza(); exit !found }' "$1"
}

for file in "$folder/microsoft-prod.list" "$folder/microsoft-prod.sources"; do
    [ -e "$file" ] || [ -L "$file" ] || continue
    { [ -f "$file" ] && [ ! -L "$file" ]; } || { echo "$file is not a regular file" >&2; exit 1; }
    others="$("other_${file##*.}" "$file")" || { echo "$file could not be read, or has no repository: $others" >&2; exit 1; }
    [ -z "$others" ] || { echo "$file has more than Microsoft's repository:" "$others" >&2; exit 1; }
    disabled="$file.disabled"   # a suffix that APT ignores
    { [ ! -e "$disabled" ] && [ ! -L "$disabled" ]; } || { echo "$disabled is already there; $file was not changed" >&2; exit 1; }
    mv "$file" "$disabled"
    echo "Left out: $file"
done
echo "In use:"
in_use="$(find "$folder" -name '*.list' -o -name '*.sources')"   # fails if it cannot read the folder
printf '%s\n' "$in_use" | sort
