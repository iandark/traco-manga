#!/usr/bin/env bash
# Builds the app and its service, signs them ad hoc and runs the checks.
# usage: run.sh WORK_DIR SAMPLES_DIR   (SAMPLES_DIR: files made by ../pdf/compare.py, and big.jpg)
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
work=$1 samples=$2
app=$work/TracoPoC.app
service=$app/Contents/XPCServices/io.github.iandark.TracoPoC.Decoder.xpc
rm -rf "$app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources" "$service/Contents/MacOS"

CARGO_TARGET_DIR=$work/target cargo build --release --quiet --manifest-path "$here/pdf-core/Cargo.toml"
mkdir -p "$work/app" && cp "$here/App.swift" "$work/app/main.swift"
swiftc -O -swift-version 5 "$here/Shared.swift" "$work/app/main.swift" -o "$app/Contents/MacOS/TracoPoC" -module-name TracoPoC &
wait
mkdir -p "$work/service" && cp "$here/Service.swift" "$work/service/main.swift"
swiftc -O -swift-version 5 -import-objc-header "$here/pdf_core.h" "$here/Shared.swift" "$work/service/main.swift" \
    "$work/target/release/libpdf_core.a" -o "$service/Contents/MacOS/Decoder" -module-name Decoder

plist() {  # FILE ID EXECUTABLE TYPE
    plutil -create xml1 "$1"
    plutil -insert CFBundleIdentifier -string "$2" "$1"
    plutil -insert CFBundleExecutable -string "$3" "$1"
    plutil -insert CFBundlePackageType -string "$4" "$1"
}
plist "$app/Contents/Info.plist" io.github.iandark.TracoPoC TracoPoC APPL
plist "$service/Contents/Info.plist" io.github.iandark.TracoPoC.Decoder Decoder 'XPC!'
plutil -insert XPCService -xml '<dict><key>ServiceType</key><string>Application</string></dict>' "$service/Contents/Info.plist"

cp "$samples"/{sample,damaged,bomba-em-smask,bomba-em-form,imagem-35mpx-600dpi}.pdf "$samples/big.jpg" "$app/Contents/Resources/"
python3 -B - "$app/Contents/Resources/lento.pdf" "$here/../pdf" <<'PY'
import sys
sys.path.insert(0, sys.argv[2])
import compare
# Four levels of forms, each drawing the next 100 times: a few hundred bytes, 100 million fills.
def form(content, following=None):
    inner = b"/XObject << /F %d 0 R >>" % following if following else b""
    return compare.stream(b"/Type /XObject /Subtype /Form /BBox [0 0 600 900] /Resources << %s >>" % inner, content)
draw = b"/F Do " * 100
objects = [form(draw, 6), form(draw, 7), form(draw, 8), form(b"0 1 0 rg 0 0 1 1 re f")]
open(sys.argv[1], "wb").write(compare.one_page(draw, *objects, resources=b"/XObject << /F 5 0 R >>"))
PY
cat > "$work/sandbox.plist" <<'P'
<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0"><dict><key>com.apple.security.app-sandbox</key><true/></dict></plist>
P
codesign --force --sign - --options runtime --entitlements "$work/sandbox.plist" "$service"
codesign --force --sign - --options runtime --entitlements "$work/sandbox.plist" "$app"
codesign --verify --deep --strict "$app"

# A server and a file that the service must not reach.
echo segredo > "$work/outside.txt"
python3 -m http.server 45680 --bind 127.0.0.1 --directory "$work/service" >/dev/null 2>&1 &
server=$!
trap 'kill $server' EXIT
sleep 1
curl -fsS -o /dev/null http://127.0.0.1:45680/ && echo "controle: servidor e arquivo acessíveis fora do sandbox"
"$app/Contents/MacOS/TracoPoC" 45680 "$work/outside.txt"
