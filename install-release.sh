#!/bin/sh
set -eu

prefix="${1:-$HOME/.local}"
app_id="dev.pages.traco_manga.Traco"
case "$prefix" in
    *"
"*) echo "The installation prefix cannot contain a line break." >&2; exit 1 ;;
    /*) ;;
    *) prefix="$PWD/$prefix" ;;
esac

# The Exec line of the menu entry, with the absolute path of the binary: launchers do
# not always inherit the shell's PATH. Per the Desktop Entry Specification the path
# goes in double quotes with ", `, $ and \ escaped; backslashes are then escaped again,
# as in any string value, and % is doubled.
desktop_exec() {
    quoted="$(printf '%s' "$1" | sed -e 's/[\\"`$]/\\&/g' -e 's/\\/\\\\/g' -e 's/%/%%/g')"
    printf 'Exec="%s" %%F' "$quoted"
}

# Copies the menu entry, replacing its Exec line; the path never becomes part of a sed
# program. Plain shell: awk is missing from some minimal systems.
install_desktop_entry() {
    install -d "$(dirname "$2")"
    exec_line="$(desktop_exec "$prefix/bin/traco")"
    while IFS= read -r line || [ -n "$line" ]; do
        case "$line" in
            Exec=*) printf '%s\n' "$exec_line" ;;
            *) printf '%s\n' "$line" ;;
        esac
    done < "$1" > "$2"
}

bundle="$(CDPATH='' cd -- "$(dirname "$0")" && pwd)"

if [ ! -x "$bundle/bin/traco" ] || [ ! -f "$bundle/share/applications/$app_id.desktop" ]; then
    echo "Run this script from the extracted Traçô release package." >&2
    exit 1
fi

install -Dm755 "$bundle/bin/traco" "$prefix/bin/traco"
install_desktop_entry "$bundle/share/applications/$app_id.desktop" \
    "$prefix/share/applications/$app_id.desktop"
install -Dm644 "$bundle/share/metainfo/$app_id.metainfo.xml" "$prefix/share/metainfo/$app_id.metainfo.xml"
# The licenses, which have to go with every copy: the folder of this script may be deleted later.
for file in "$bundle"/share/doc/traco/*; do
    install -Dm644 "$file" "$prefix/share/doc/traco/$(basename "$file")"
done
for dir in "$bundle"/share/icons/hicolor/*/; do
    [ -d "$dir" ] || continue
    size="$(basename "$dir")"
    install -Dm644 "$dir/apps/$app_id.png" \
        "$prefix/share/icons/hicolor/$size/apps/$app_id.png"
done

if command -v gtk-update-icon-cache >/dev/null; then
    gtk-update-icon-cache -qtf "$prefix/share/icons/hicolor" || true
fi
if command -v update-desktop-database >/dev/null; then
    update-desktop-database -q "$prefix/share/applications" || true
fi
echo "Traçô installed to $prefix/bin/traco"
