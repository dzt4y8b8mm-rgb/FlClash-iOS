#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
CONCORD_DIR="$ROOT_DIR/concord"
TARGET_TRIPLE="${1:-aarch64-apple-ios}"
MIN_IOS="${IPHONEOS_DEPLOYMENT_TARGET:-15.0}"
OUT_FRAMEWORK="$ROOT_DIR/ios/Frameworks/Concord.framework"

echo "==> Building concord-ios ($TARGET_TRIPLE, min iOS $MIN_IOS)"
pushd "$CONCORD_DIR" >/dev/null
rustup target add "$TARGET_TRIPLE"

export IPHONEOS_DEPLOYMENT_TARGET="$MIN_IOS"
export CONCORD_PRODUCT_NAME="FlClash"
export CFLAGS_aarch64_apple_ios="-DNDEBUG -mios-version-min=$MIN_IOS"
export CXXFLAGS_aarch64_apple_ios="-DNDEBUG -mios-version-min=$MIN_IOS"

cargo build --release --locked --target "$TARGET_TRIPLE" -p concord-ios
STATIC_LIB="$CONCORD_DIR/target/$TARGET_TRIPLE/release/libconcord_ios.a"
popd >/dev/null

if [[ ! -f "$STATIC_LIB" ]]; then
  echo "ERROR: Expected static library not found at $STATIC_LIB" >&2
  exit 1
fi
echo "==> Built static library: $(du -h "$STATIC_LIB" | awk '{print $1}')"

SDK_PATH="$(xcrun --sdk iphoneos --show-sdk-path)"
rm -rf "$OUT_FRAMEWORK"
mkdir -p "$OUT_FRAMEWORK"

echo "==> Wrapping libconcord_ios.a into dynamic Concord.framework"
xcrun --sdk iphoneos clang \
  -target "arm64-apple-ios${MIN_IOS}" \
  -isysroot "$SDK_PATH" \
  -dynamiclib \
  -install_name "@rpath/Concord.framework/Concord" \
  -Wl,-force_load,"$STATIC_LIB" \
  -Wl,-exported_symbol,_concord_start \
  -Wl,-exported_symbol,_concord_memory_pressure \
  -Wl,-exported_symbol,_concord_init_dart_api \
  -Wl,-exported_symbol,_concord_open \
  -Wl,-exported_symbol,_concord_open_callback \
  -Wl,-exported_symbol,_concord_send \
  -Wl,-exported_symbol,_concord_close \
  -Wl,-exported_symbol,_concord_adopt_fd \
  -Wl,-exported_symbol,_concord_listen \
  -Wl,-exported_symbol,_concord_listen_stop \
  -Wl,-dead_strip \
  -framework Foundation \
  -framework Security \
  -framework SystemConfiguration \
  -framework Network \
  -lresolv \
  -lc++ \
  -o "$OUT_FRAMEWORK/Concord"

strip -x "$OUT_FRAMEWORK/Concord"

cat > "$OUT_FRAMEWORK/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>CFBundleDevelopmentRegion</key>
	<string>en</string>
	<key>CFBundleExecutable</key>
	<string>Concord</string>
	<key>CFBundleIdentifier</key>
	<string>${FLCLASH_BUNDLE_ID:-com.follow.clash}.Concord</string>
	<key>CFBundleInfoDictionaryVersion</key>
	<string>6.0</string>
	<key>CFBundleName</key>
	<string>Concord</string>
	<key>CFBundlePackageType</key>
	<string>FMWK</string>
	<key>CFBundleShortVersionString</key>
	<string>1.0.0</string>
	<key>CFBundleSupportedPlatforms</key>
	<array>
		<string>iPhoneOS</string>
	</array>
	<key>CFBundleVersion</key>
	<string>1</string>
	<key>MinimumOSVersion</key>
	<string>${MIN_IOS}</string>
</dict>
</plist>
EOF

echo "==> Verifying Concord.framework"
file "$OUT_FRAMEWORK/Concord"
lipo -info "$OUT_FRAMEWORK/Concord"
otool -L "$OUT_FRAMEWORK/Concord"
echo "==> Exported concord_* symbols:"
EXPORTS="$(nm -gU "$OUT_FRAMEWORK/Concord" | grep ' _concord_' || true)"
echo "$EXPORTS"
for sym in \
  _concord_start \
  _concord_memory_pressure \
  _concord_init_dart_api \
  _concord_open \
  _concord_open_callback \
  _concord_send \
  _concord_close \
  _concord_adopt_fd \
  _concord_listen \
  _concord_listen_stop; do
  if ! grep -q " ${sym}\$" <<<"$EXPORTS"; then
    echo "ERROR: Missing exported symbol $sym in Concord.framework" >&2
    exit 1
  fi
done
echo "==> Concord.framework ready ($(du -h "$OUT_FRAMEWORK/Concord" | awk '{print $1}'))"
