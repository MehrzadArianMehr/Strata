#!/bin/bash
# Builds dist/Strata.app for Intel and Apple Silicon Macs.
#   scripts/build-app.sh            universal release build
#   scripts/build-app.sh --native   this Mac's architecture only, faster
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."
name=Strata
case "${1:-}" in
  "") archs=(x86_64 arm64) ;;
  --native) archs=("$(uname -m)") ;;
  *) echo "usage: $0 [--native]" >&2; exit 2 ;;
esac
# Each architecture has its own build folder: SwiftPM shares one build
# database between triples in the same folder.
bins=()
for arch in "${archs[@]}"; do
  build=(swift build -c release --product "$name" --scratch-path ".build/$arch" --triple "$arch-apple-macosx15.0")
  "${build[@]}"
  bins+=("$("${build[@]}" --show-bin-path)/$name")
done
work="$(mktemp -d)"
trap '/bin/rm -rf "$work"' EXIT
app="$PWD/dist/$name.app"
mkdir -p "$work/AppIcon.iconset" "$app/Contents/MacOS" "$app/Contents/Resources"
icon="Resources/$name.png"
for size in 16 32 128 256 512; do
  sips -z "$size" "$size" "$icon" --out "$work/AppIcon.iconset/icon_${size}x${size}.png" >/dev/null
  sips -z "$((size * 2))" "$((size * 2))" "$icon" --out "$work/AppIcon.iconset/icon_${size}x${size}@2x.png" >/dev/null
done
iconutil -c icns "$work/AppIcon.iconset" -o "$app/Contents/Resources/AppIcon.icns"
cp Resources/Info.plist "$app/Contents/"
/bin/rm -rf "$app/Contents/Resources/Art"
cp -R Resources/Art "$app/Contents/Resources/Art"
lipo -create "${bins[@]}" -output "$app/Contents/MacOS/$name"
# The symbols name every folder of the Mac it was built on.
strip -S -x "$app/Contents/MacOS/$name" 2>/dev/null
codesign --force --sign - "$app"
codesign --verify --strict "$app"
echo "$app ($(lipo -archs "$app/Contents/MacOS/$name"))"
