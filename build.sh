#!/bin/bash
# Builds DJ Set Recorder.app (universal: Apple Silicon + Intel).
#   bash build.sh        build, copy to Applications and open
#   bash build.sh --ci   build only (used by GitHub Actions)
set -euo pipefail
cd "$(dirname "$0")"

if ! command -v swiftc >/dev/null 2>&1; then
  echo "Apple developer tools are needed. An installer will open now:"
  echo "click Install, wait until it finishes, then run this script again."
  xcode-select --install || true
  exit 1
fi

APP="build/DJ Set Recorder.app"
BIN="$APP/Contents/MacOS/DJSetRecorder"
rm -rf build
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"

for ARCH in arm64 x86_64; do
  echo "Building for ${ARCH}..."
  swiftc -O -parse-as-library -swift-version 5 \
    -target "$ARCH-apple-macos14.4" \
    Sources/*.swift \
    -o "build/DJSetRecorder-$ARCH"
done
lipo -create build/DJSetRecorder-arm64 build/DJSetRecorder-x86_64 -output "$BIN"
rm build/DJSetRecorder-arm64 build/DJSetRecorder-x86_64

cp Info.plist "$APP/Contents/Info.plist"
codesign --force --sign - "$APP"

if [[ "${1:-}" == "--ci" ]]; then
  echo "Built: $APP"
  exit 0
fi

DEST="/Applications/DJ Set Recorder.app"
if rm -rf "$DEST" 2>/dev/null && cp -R "$APP" "$DEST" 2>/dev/null; then
  echo "Done: the app is in Applications."
else
  DEST="$(pwd)/$APP"
  echo "Done: the app is here: $DEST"
fi
open "$DEST"
