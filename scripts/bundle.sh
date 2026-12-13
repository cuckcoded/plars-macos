#!/bin/bash
# Build Plars.app into dist/: the Rust core, the Swift app, the icon.
# TINYMIST=/path/to/tinymist puts that binary inside the app as well.
set -euo pipefail
cd "$(dirname "$0")/.."
CONFIG=${CONFIG:-release}

(cd core && cargo build --release)
swift build -c "$CONFIG" --product Plars
BIN="$(swift build -c "$CONFIG" --show-bin-path)/Plars"

APP=dist/Plars.app
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN" "$APP/Contents/MacOS/Plars"
cp Resources/Info.plist "$APP/Contents/Info.plist"
printf 'APPL????' > "$APP/Contents/PkgInfo"

ICONSET="$(mktemp -d)/AppIcon.iconset"
mkdir -p "$ICONSET"
for s in 16 32 128 256 512; do
    sips -z $s $s Resources/AppIcon.png --out "$ICONSET/icon_${s}x${s}.png" >/dev/null
    sips -z $((s * 2)) $((s * 2)) Resources/AppIcon.png --out "$ICONSET/icon_${s}x${s}@2x.png" >/dev/null
done
iconutil -c icns "$ICONSET" -o "$APP/Contents/Resources/AppIcon.icns"

# ad-hoc signatures, so the app runs on Apple silicon without a developer ID;
# nested code first, then the bundle (--deep is deprecated for signing)
if [ -n "${TINYMIST:-}" ]; then
    cp "$TINYMIST" "$APP/Contents/MacOS/tinymist"
    codesign --force --sign - "$APP/Contents/MacOS/tinymist"
fi
codesign --force --sign - "$APP"
codesign --verify --strict --verbose=1 "$APP"
echo "Built $APP"
