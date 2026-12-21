#!/bin/bash
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."
name=Strata
swift build --product "$name"
bin="$(swift build --show-bin-path)/$name"
work="$(mktemp -d)"
trap '/bin/rm -rf "$work"' EXIT
app="$PWD/dist/$name.app"
mkdir -p "$work/AppIcon.iconset" "$app/Contents/MacOS" "$app/Contents/Resources"
sips -s format png "Resources/$name.svg" --out "$work/icon.png" >/dev/null
for size in 16 32 128 256 512; do
  sips -z "$size" "$size" "$work/icon.png" --out "$work/AppIcon.iconset/icon_${size}x${size}.png" >/dev/null
  sips -z "$((size * 2))" "$((size * 2))" "$work/icon.png" --out "$work/AppIcon.iconset/icon_${size}x${size}@2x.png" >/dev/null
done
iconutil -c icns "$work/AppIcon.iconset" -o "$app/Contents/Resources/AppIcon.icns"
cp Resources/Info.plist "$app/Contents/"
cp "$bin" "$app/Contents/MacOS/"
codesign --force --sign - "$app"
codesign --verify --strict "$app"
printf '%s\n' "$app"
