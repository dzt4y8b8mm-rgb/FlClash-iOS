#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
SRC_ICON="$ROOT_DIR/assets/images/icon.png"
ICONSET_DIR="$ROOT_DIR/ios/Runner/Assets.xcassets/AppIcon.appiconset"

if [[ ! -f "$SRC_ICON" ]]; then
  echo "ERROR: Source icon not found at $SRC_ICON" >&2
  exit 1
fi

mkdir -p "$ICONSET_DIR"

# Flatten alpha onto opaque white so iOS SpringBoard never renders black alpha halos
FLAT_ICON="$(mktemp -t flclash_icon_XXXXXX).png"
trap 'rm -f "$FLAT_ICON"' EXIT
python3 - "$SRC_ICON" "$FLAT_ICON" <<'PY' || cp "$SRC_ICON" "$FLAT_ICON"
import sys
try:
    from PIL import Image
    im = Image.open(sys.argv[1]).convert("RGBA")
    bg = Image.new("RGBA", im.size, (255, 255, 255, 255))
    bg.alpha_composite(im)
    bg.convert("RGB").save(sys.argv[2], "PNG")
except Exception:
    sys.exit(1)
PY

make_icon() {
  local px="$1"
  local name="$2"
  sips -z "$px" "$px" "$FLAT_ICON" --out "$ICONSET_DIR/$name" >/dev/null
}

make_icon 40   Icon-App-20x20@2x.png
make_icon 60   Icon-App-20x20@3x.png
make_icon 29   Icon-App-29x29@1x.png
make_icon 58   Icon-App-29x29@2x.png
make_icon 87   Icon-App-29x29@3x.png
make_icon 80   Icon-App-40x40@2x.png
make_icon 120  Icon-App-40x40@3x.png
make_icon 120  Icon-App-60x60@2x.png
make_icon 180  Icon-App-60x60@3x.png
make_icon 20   Icon-App-20x20@1x.png
make_icon 40   Icon-App-40x40@1x.png
make_icon 76   Icon-App-76x76@1x.png
make_icon 152  Icon-App-76x76@2x.png
make_icon 167  Icon-App-83.5x83.5@2x.png
make_icon 1024 Icon-App-1024x1024@1x.png

cat > "$ICONSET_DIR/Contents.json" <<'JSON'
{
  "images" : [
    { "size" : "20x20", "idiom" : "iphone", "filename" : "Icon-App-20x20@2x.png", "scale" : "2x" },
    { "size" : "20x20", "idiom" : "iphone", "filename" : "Icon-App-20x20@3x.png", "scale" : "3x" },
    { "size" : "29x29", "idiom" : "iphone", "filename" : "Icon-App-29x29@1x.png", "scale" : "1x" },
    { "size" : "29x29", "idiom" : "iphone", "filename" : "Icon-App-29x29@2x.png", "scale" : "2x" },
    { "size" : "29x29", "idiom" : "iphone", "filename" : "Icon-App-29x29@3x.png", "scale" : "3x" },
    { "size" : "40x40", "idiom" : "iphone", "filename" : "Icon-App-40x40@2x.png", "scale" : "2x" },
    { "size" : "40x40", "idiom" : "iphone", "filename" : "Icon-App-40x40@3x.png", "scale" : "3x" },
    { "size" : "60x60", "idiom" : "iphone", "filename" : "Icon-App-60x60@2x.png", "scale" : "2x" },
    { "size" : "60x60", "idiom" : "iphone", "filename" : "Icon-App-60x60@3x.png", "scale" : "3x" },
    { "size" : "20x20", "idiom" : "ipad", "filename" : "Icon-App-20x20@1x.png", "scale" : "1x" },
    { "size" : "20x20", "idiom" : "ipad", "filename" : "Icon-App-20x20@2x.png", "scale" : "2x" },
    { "size" : "29x29", "idiom" : "ipad", "filename" : "Icon-App-29x29@1x.png", "scale" : "1x" },
    { "size" : "29x29", "idiom" : "ipad", "filename" : "Icon-App-29x29@2x.png", "scale" : "2x" },
    { "size" : "40x40", "idiom" : "ipad", "filename" : "Icon-App-40x40@1x.png", "scale" : "1x" },
    { "size" : "40x40", "idiom" : "ipad", "filename" : "Icon-App-40x40@2x.png", "scale" : "2x" },
    { "size" : "76x76", "idiom" : "ipad", "filename" : "Icon-App-76x76@1x.png", "scale" : "1x" },
    { "size" : "76x76", "idiom" : "ipad", "filename" : "Icon-App-76x76@2x.png", "scale" : "2x" },
    { "size" : "83.5x83.5", "idiom" : "ipad", "filename" : "Icon-App-83.5x83.5@2x.png", "scale" : "2x" },
    { "size" : "1024x1024", "idiom" : "ios-marketing", "filename" : "Icon-App-1024x1024@1x.png", "scale" : "1x" }
  ],
  "info" : { "version" : 1, "author" : "xcode" }
}
JSON

echo "==> Generated iOS AppIcon.appiconset"
