#!/bin/bash
set -euo pipefail

if [[ $# -lt 1 || $# -gt 3 ]]; then
    echo "Usage: $0 /path/to/ClipRewind.app [version] [output-directory]" >&2
    exit 2
fi

APP_PATH="${1%/}"
VERSION="${2:-0.1.0}"
OUTPUT_DIR="${3:-dist}"

if [[ ! -d "$APP_PATH" || ! -f "$APP_PATH/Contents/Info.plist" ]]; then
    echo "App bundle not found: $APP_PATH" >&2
    exit 1
fi

if [[ ! "$VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
    echo "Version must use MAJOR.MINOR.PATCH format, for example 0.1.0." >&2
    exit 2
fi

INFO_PLIST="$APP_PATH/Contents/Info.plist"
APP_VERSION=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$INFO_PLIST")
APP_EXECUTABLE=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleExecutable' "$INFO_PLIST")
EXECUTABLE_PATH="$APP_PATH/Contents/MacOS/$APP_EXECUTABLE"

if [[ "$APP_VERSION" != "$VERSION" ]]; then
    echo "App version is $APP_VERSION, requested ZIP version is $VERSION." >&2
    exit 1
fi

if [[ ! -f "$EXECUTABLE_PATH" ]]; then
    echo "App executable not found: $EXECUTABLE_PATH" >&2
    exit 1
fi

ARCHS=$(/usr/bin/lipo -archs "$EXECUTABLE_PATH")
if [[ "$ARCHS" != "arm64" ]]; then
    echo "Expected an arm64-only app; found architecture(s): $ARCHS" >&2
    exit 1
fi

/usr/bin/codesign --verify --deep --strict --verbose=2 "$APP_PATH"
xcrun stapler validate "$APP_PATH"

mkdir -p "$OUTPUT_DIR"
VERSIONED_ZIP="$OUTPUT_DIR/ClipRewind-$VERSION-macos-arm64.zip"
LATEST_ZIP="$OUTPUT_DIR/ClipRewind-macos-arm64.zip"

/usr/bin/ditto -c -k --sequesterRsrc --keepParent "$APP_PATH" "$VERSIONED_ZIP"
/bin/cp "$VERSIONED_ZIP" "$LATEST_ZIP"
(cd "$OUTPUT_DIR" && /usr/bin/shasum -a 256 "$(basename "$VERSIONED_ZIP")" "$(basename "$LATEST_ZIP")" > SHA256SUMS.txt)

echo "Created release assets:"
echo "  $VERSIONED_ZIP"
echo "  $LATEST_ZIP"
echo "  $OUTPUT_DIR/SHA256SUMS.txt"
