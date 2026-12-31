#!/bin/sh
# Builds the AppImage from linux/target/release/traco. Run it on Ubuntu 24.04, like the
# build of the binary: the AppImage bundles every library except glibc, so it only
# opens on systems with the same glibc (2.39) or newer.
# GTK and libadwaita come from GNOME's official source: Ubuntu's libadwaita has
# its own colors, and 24.04's version (1.5) does not follow the system accent.
set -eu

version="${1:?Usage: packaging/build-appimage.sh VERSION [OUTPUT_DIR]}"
out="${2:-dist}"
app_id="io.github.iandark.Traco"
root="$(CDPATH='' cd -- "$(dirname "$0")/.." && pwd)"
work="$root/linux/target/appimage"
prefix="$work/prefix"
appdir="$work/AppDir"
umask 022

case "$out" in
    /*) ;;
    *) out="$root/$out" ;;
esac

if [ ! -x "$root/linux/target/release/traco" ]; then
    echo "Release binary missing; run cargo build --release in linux/ first." >&2
    exit 1
fi

: "${SOURCE_DATE_EPOCH:=$(git -C "$root" log -1 --format=%ct)}"
export SOURCE_DATE_EPOCH

# download URL SHA256 FILE: a file that does not match stops the build.
download() { "$root/packaging/download.sh" "$@"; }

# build_library NAME VERSION SHA256 [MESON_OPTIONS]
build_library() {
    name="$1-$2"
    download "https://download.gnome.org/sources/$1/${2%.*}/$name.tar.xz" "$3" "$work/$name.tar.xz"
    shift 3
    rm -rf "${work:?}/$name"
    tar -xf "$work/$name.tar.xz" -C "$work"
    # Changes of ours, each one with its reason and its date, as the LGPL asks.
    change="$root/packaging/licenses/$name.patch"
    if [ -f "$change" ]; then
        patch --directory="$work/$name" --strip=1 --fuzz=0 < "$change"
        install -Dm644 "$change" "$appdir/usr/share/doc/$name/traco.patch"
    fi
    meson setup "$work/$name/build" "$work/$name" --prefix="$prefix" --libdir=lib \
        --buildtype=release --wrap-mode=nofallback -Dintrospection=disabled "$@"
    meson install -C "$work/$name/build"
    install -Dm644 "$work/$name/COPYING" "$appdir/usr/share/doc/$name/copyright"
    echo "$name https://download.gnome.org/sources/$([ ! -f "$change" ] || echo ", changed: see usr/share/doc/$name/traco.patch")" >> "$work/sources.txt"
}

rm -rf "$prefix" "$appdir"
mkdir -p "$work" "$out"
rm -rf "$work/sources.txt" "$work/runtime"
export PKG_CONFIG_PATH="$prefix/lib/pkgconfig"
export LD_LIBRARY_PATH="$prefix/lib"
export PATH="$prefix/bin:$PATH"

# libtiff from its official source, without JBIG: Ubuntu's links JBIG-KIT, which is
# GPL. GTK needs libtiff, but Traçô decodes its pages with the image crate.
tiff=tiff-4.7.2
download "https://download.osgeo.org/libtiff/$tiff.tar.xz" \
    4996f0c4f93094719b1ca5c6279b20e588773ba8a247533e486416fb662ddb88 "$work/$tiff.tar.xz"
rm -rf "${work:?}/$tiff"
tar -xf "$work/$tiff.tar.xz" -C "$work"
cmake -S "$work/$tiff" -B "$work/$tiff/build" -G Ninja -DCMAKE_BUILD_TYPE=Release \
    -DCMAKE_INSTALL_PREFIX="$prefix" -DCMAKE_INSTALL_LIBDIR=lib -Djbig=OFF \
    -Dtiff-tools=OFF -Dtiff-tests=OFF -Dtiff-contrib=OFF -Dtiff-docs=OFF -Dtiff-cxx=OFF -Dtiff-static=OFF
cmake --build "$work/$tiff/build" --target install
install -Dm644 "$work/$tiff/LICENSE.md" "$appdir/usr/share/doc/$tiff/copyright"
echo "$tiff https://download.osgeo.org/libtiff/" >> "$work/sources.txt"

build_library gtk 4.16.13 ddf3d9e12b848139a945d191d5ca56b78d0647f53b55b8bca5f9902b61624498 \
    -Dvulkan=disabled -Dmedia-gstreamer=disabled -Dprint-cups=disabled \
    -Dbuild-demos=false -Dbuild-examples=false -Dbuild-tests=false -Dbuild-testsuite=false
build_library libadwaita 1.6.10 714a486e748e1b7de29101436fba3bbb61f74997f373c6af9651e23e859eb1f6 \
    -Dvapi=false -Dtests=false -Dexamples=false

# GTK 4.16 draws its SVG icons with a gdk-pixbuf module, which linuxdeploy does not
# find by itself. Without a path in the cache, the module is looked up next to the
# bundled libraries instead of in the folder it had on the build machine.
pixbuf_dir="$(pkg-config --variable=gdk_pixbuf_binarydir gdk-pixbuf-2.0)"
svg_loader="$pixbuf_dir/loaders/libpixbufloader-svg.so"
mkdir -p "$appdir/usr/lib" "$appdir/apprun-hooks"
"$(pkg-config --variable=gdk_pixbuf_query_loaders gdk-pixbuf-2.0)" "$svg_loader" \
    | sed "s|$pixbuf_dir/loaders/||" > "$appdir/usr/lib/loaders.cache"
grep -q '^"libpixbufloader-svg.so"' "$appdir/usr/lib/loaders.cache"

# GTK's own settings schemas: without any compiled schema GLib has no schema source
# at all (a CRITICAL at start), and GTK's file chooser aborts when its schema is
# missing. Systems that lack them (Fedora and Arch without GTK 4) get these.
install -d "$appdir/usr/share/glib-2.0/schemas"
cp "$prefix"/share/glib-2.0/schemas/org.gtk.gtk4.*.gschema.xml "$appdir/usr/share/glib-2.0/schemas/"
glib-compile-schemas --strict "$appdir/usr/share/glib-2.0/schemas"

# gdk-pixbuf picks the SVG loader by the MIME type GIO guesses, which needs a MIME
# database; without one, GTK's icons fail with "Unrecognized image file format".
# Ours knows only SVG and comes from the definition below (written for Traçô, not
# copied from shared-mime-info); a system database, when present, comes first.
install -d "$appdir/usr/share/mime/packages"
cat > "$appdir/usr/share/mime/packages/traco.xml" << 'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<mime-info xmlns="http://www.freedesktop.org/standards/shared-mime-info">
  <mime-type type="image/svg+xml">
    <comment>SVG image</comment>
    <magic priority="80">
      <match type="string" value="&lt;svg" offset="0:256"/>
    </magic>
    <glob pattern="*.svg"/>
  </mime-type>
</mime-info>
EOF
update-mime-database "$appdir/usr/share/mime"

# AppRun sources these hooks; $this_dir is its own folder, the same as $APPDIR when the
# AppImage runtime starts it, and the only one when someone runs the extracted AppRun.
cat > "$appdir/apprun-hooks/gdk-pixbuf.sh" << 'EOF'
export GDK_PIXBUF_MODULE_FILE="$this_dir/usr/lib/loaders.cache"
export XDG_DATA_DIRS="${XDG_DATA_DIRS:-/usr/local/share:/usr/share}:$this_dir/usr/share"
EOF
install -Dm644 "$root/linux/data/$app_id.metainfo.xml" "$appdir/usr/share/metainfo/$app_id.metainfo.xml"

for file in "$root/LICENSE" "$root/NOTICE" "$root/packaging/licenses/copyright" "$root/CHANGELOG.md" "$root/linux/target/licenses/third-party.txt"; do
    install -Dm644 "$file" "$appdir/usr/share/doc/traco/$(basename "$file")"
done

# This linuxdeploy includes the AppImage plugin and appimagetool, which would
# otherwise download the latest runtime during the build.
linuxdeploy="$work/linuxdeploy.AppImage"
download https://github.com/linuxdeploy/linuxdeploy/releases/download/1-alpha-20251107-1/linuxdeploy-x86_64.AppImage \
    c20cd71e3a4e3b80c3483cef793cda3f4e990aca14014d23c544ca3ce1270b4d "$linuxdeploy"
download https://github.com/AppImage/type2-runtime/releases/download/20251108/runtime-x86_64 \
    2fca8b443c92510f1483a883f60061ad09b46b978b2631c807cd873a47ec260d "$work/type2-runtime"
# Its parts, with their notices: packaging/licenses/appimage-runtime.tsv.
"$root/packaging/sources.py" runtime "$work" "$appdir/usr/share/doc/appimage-runtime/copyright"
chmod +x "$linuxdeploy"
cd "$work"
export APPIMAGE_EXTRACT_AND_RUN=1
"$linuxdeploy" \
    --appdir "$appdir" \
    --executable "$root/linux/target/release/traco" \
    --library "$svg_loader" \
    --desktop-file "$root/linux/data/$app_id.desktop" \
    --icon-file "$root/linux/data/icons/hicolor/512x512/apps/$app_id.png"

# Every bundled library runs in Traçô's process, so its license must allow that: each one
# must have been reviewed, and none may be forbidden (GPL without a linking exception).
# A new dependency stops the build here until someone reviews it.
review="$root/packaging/licenses/appimage-libraries.tsv"
problems="$(find "$appdir/usr/lib" -name '*.so*' \( -type f -o -type l \) -printf '%f\n' | sed 's/\.so.*//' | sort -u \
    | awk -F '\t' -v review="$review" '
        BEGIN { while ((getline line < review) > 0) if (line !~ /^#/) { split(line, f, "\t"); decision[f[1]] = f[2] } }
        !($0 in decision) { print $0 ": not reviewed"; next }
        decision[$0] == "forbidden" { print $0 ": forbidden" }')"
if [ -n "$problems" ]; then
    printf '%s\n' "$problems" >&2
    echo "See packaging/licenses/appimage-libraries.tsv." >&2
    exit 1
fi
# And every one must still find all its symbols.
if LD_LIBRARY_PATH="$appdir/usr/lib" ldd -r "$appdir/usr/bin/traco" 2>&1 | grep -E 'not found|undefined symbol'; then
    echo "A bundled library is missing or incompatible." >&2
    exit 1
fi

# linuxdeploy copies the license of the Ubuntu libraries it bundles, but misses
# some. The build stops if one has no license file.
for library in "$appdir"/usr/lib/*.so*; do
    name="$(basename "$library")"
    [ ! -e "$prefix/lib/$name" ] || continue   # built above, with its license
    package="$(dpkg-query --search "*/$name" | head -n 1 | cut -d: -f1)"
    [ -e "$appdir/usr/share/doc/$package/copyright" ] \
        || install -Dm644 "/usr/share/doc/$package/copyright" "$appdir/usr/share/doc/$package/copyright"
done

# The LGPL also requires offering their exact source code: sources.py, at the end, makes the file.
{
    echo "Source code of the libraries in this AppImage."
    echo
    echo "Traçô uses GTK, libadwaita and other libraries under the GNU LGPL, whose text is in"
    echo "usr/share/common-licenses. They are separate files, in usr/lib, and may be replaced."
    echo
    echo "The source of the libraries under the LGPL, and of the runtime of the AppImage, is in the file"
    echo "traco-v$version-appimage-sources.tar, published next to this AppImage. All of them come from:"
    echo
    cat "$work/sources.txt"
    echo
    echo "Ubuntu source packages, at https://launchpad.net/ubuntu/+source/NAME/VERSION:"
    for doc in "$appdir"/usr/share/doc/*/; do
        dpkg-query --show --showformat='${source:Package}/${source:Version}\n' "$(basename "$doc")" 2> /dev/null || true
    done | sort -u
} > "$appdir/usr/share/doc/traco/library-sources.txt"
grep -q "^$tiff " "$appdir/usr/share/doc/traco/library-sources.txt"
# Those copyright files refer to the GPL and the LGPL by this path, which only exists
# on Debian and its derivatives.
mkdir -p "$appdir/usr/share/common-licenses"
cp -L /usr/share/common-licenses/* "$appdir/usr/share/common-licenses/"

# GitHub's runners make /usr/share writable by everyone, and linuxdeploy keeps that.
find "$appdir/usr/share" -type f -exec chmod 644 {} +
chmod -R go-w "$appdir"

LDAI_RUNTIME_FILE="$work/type2-runtime" LDAI_OUTPUT="$out/traco-v${version}-x86_64.AppImage" \
    "$linuxdeploy" --appdir "$appdir" --output appimage
test -f "$out/traco-v${version}-x86_64.AppImage"
# Not only what was installed: what is in the file. In the log, the version of each library.
"$root/packaging/appimage-libraries.sh" check "$out/traco-v${version}-x86_64.AppImage" "$work/libraries.tsv"
"$root/packaging/sources.py" appimage "$work" "$out/traco-v${version}-appimage-sources.tar"
