#!/usr/bin/env bash
# Makes the files of a release for macOS: the disk image with the app, and the source code that the
# license of the Java inside it asks for. After prepare.sh. Nothing is published.
#
# usage: release.sh OUTPUT_FOLDER
#
#   SIGN_IDENTITY   the "Developer ID Application: ..." of the keychain. Without it the signature is
#                   ad hoc: good for a trial, but macOS refuses the app in another computer
#   NOTARY_PROFILE  what `xcrun notarytool store-credentials` saved, to have it notarized by Apple
#   APP_IDENTIFIER  another identifier, for a trial that does not touch the data of the installed app
#
# Only for Apple silicon for now. check_release.py checks what it made.
set -euo pipefail

here=$(cd "$(dirname "$0")" && pwd)
root=$(dirname "$here")
build=$here/.build
. "$here/downloads.sh"

[ $# = 1 ] || { sed -n '5s/^# //p' "$0" >&2; exit 2; }
arch=arm64
identity=${SIGN_IDENTITY:--}
[ -z "${NOTARY_PROFILE:-}" ] || [ "$identity" != - ] || fail "NOTARY_PROFILE needs SIGN_IDENTITY"
[ -d "$build/java/$arch" ] || fail "run prepare.sh first"
mkdir -p "$1"
output=$(cd "$1" && pwd)
version=$(python3 -c 'import sys, tomllib; print(tomllib.load(open(sys.argv[1], "rb"))["package"]["version"])' "$root/linux/Cargo.toml")
name=traco-v$version-macos

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

echo "app $version"
xcodebuild -project "$here/Traco.xcodeproj" -scheme Traco -configuration Release -destination 'generic/platform=macOS' \
    -derivedDataPath "$build/release" ARCHS=$arch MARKETING_VERSION="$version" CURRENT_PROJECT_VERSION="$version" \
    ${APP_IDENTIFIER:+APP_IDENTIFIER="$APP_IDENTIFIER"} build >"$build/release.log" 2>&1 ||
    { grep -E 'error:|\*\*' "$build/release.log" >&2 || tail -30 "$build/release.log" >&2; fail "the build failed; see $build/release.log"; }
mkdir "$work/image"
app=$work/image/Traçô.app   # the name in the Finder and in the search
ditto "$build/release/Build/Products/Release/Traco.app" "$app"
# The name in the menu bar: Xcode always takes it from the one of the program, which has no accents.
plutil -replace CFBundleName -string "Traçô" "$app/Contents/Info.plist"
find "$app/Contents/Resources/java" -mindepth 1 -maxdepth 1 ! -name "$arch" -exec rm -r {} +

echo "notices"
licenses=$app/Contents/Resources/Licenses
mkdir "$licenses"
cp "$root/LICENSE" "$root/NOTICE" "$licenses/"
"$here/notices.sh" "$licenses/third-party.txt"

# The symbols for a debugger have the folders of who built it.
for program in "$app/Contents/MacOS/Traco" "$app/Contents/MacOS/Supervisor" "$app/Contents/XPCServices/Decoder.xpc/Contents/MacOS/Decoder"; do
    strip -S "$program" 2>>"$work/strip.log" || { cat "$work/strip.log" >&2; fail "could not strip $program"; }
done

# From the inside out, each with only the permissions that it needs. What is in the folder of Java is not
# signed by the signature of the app.
echo "signature"
options=(--force --options runtime --sign "$identity")
[ "$identity" = - ] || options+=(--timestamp)
sign() { codesign "${options[@]}" "$@" 2>>"$work/codesign.log" || { cat "$work/codesign.log" >&2; fail "could not sign"; }; }
java=$app/Contents/Resources/java/$arch
find "$java" -type f \( -name '*.dylib' -o -name jspawnhelper \) -print0 >"$work/libraries"
while IFS= read -r -d '' file; do sign "$file"; done <"$work/libraries"
sign --entitlements "$here/Config/Java.entitlements" "$java/bin/java"
sign "$app/Contents/MacOS/Supervisor"
sign --entitlements "$here/Config/Decoder.entitlements" "$app/Contents/XPCServices/Decoder.xpc"
sign --entitlements "$here/Config/Traco.entitlements" "$app"

notarize() {  # FILE
    xcrun notarytool submit "$1" --keychain-profile "$NOTARY_PROFILE" --wait --output-format json >"$work/notary.json" ||
        { cat "$work/notary.json" >&2; fail "could not send it to Apple"; }
    if ! grep -q '"status" *: *"Accepted"' "$work/notary.json"; then
        xcrun notarytool log "$(sed -n 's/.*"id" *: *"\([^"]*\)".*/\1/p' "$work/notary.json")" --keychain-profile "$NOTARY_PROFILE" >&2
        fail "Apple refused it"
    fi
}

# The app has its own ticket: it opens without the network also after it leaves the image.
if [ -n "${NOTARY_PROFILE:-}" ]; then
    echo "notarization"
    ditto -c -k --keepParent "$app" "$work/app.zip"
    notarize "$work/app.zip"
    xcrun stapler staple -q "$app"
fi

echo "disk image"
ln -s /Applications "$work/image/Applications"
image=$output/$name-$arch.dmg
rm -f "$image"
hdiutil create -quiet -volname "Traçô" -srcfolder "$work/image" -fs APFS -format ULFO "$image"
if [ "$identity" != - ]; then codesign --force --timestamp --sign "$identity" "$image"; fi
if [ -n "${NOTARY_PROFILE:-}" ]; then
    notarize "$image"
    xcrun stapler staple -q "$image"
fi

# The other components only ask for their notices.
echo "source code of Java"
source=$work/$name-sources
mkdir "$source"
cp "$(download "$JDK_SOURCES_URL" "$JDK_SOURCES_SHA256")" "$source/${JDK_SOURCES_URL##*/}"
cp "$here/prepare.sh" "$here/downloads.sh" "$here/Config/Java.entitlements" "$source/"
cat >"$source/README.txt" <<TEXT
Source code of the Java in Traçô $version for macOS, as its license asks (GPL-2.0 with the Classpath Exception).

${JDK_SOURCES_URL##*/}
    Eclipse Temurin $JDK_VERSION, whole, as published by Adoptium with the JDK that was used:
    ${JDK}_aarch64_mac_hotspot_$JDK_VERSION.tar.gz
    SHA-256 $JDK_SHA256_arm64
prepare.sh, downloads.sh, Java.entitlements
    How that JDK was reduced with jlink and signed: the function "java" of prepare.sh.

It is not needed to use Traçô.
TEXT
COPYFILE_DISABLE=1 tar --uid 0 --gid 0 --uname root --gname wheel -cf "$output/$name-sources.tar" -C "$work" "$name-sources"
ls -lh "$output/$name-$arch.dmg" "$output/$name-sources.tar" | awk '{ print $5, $NF }'
