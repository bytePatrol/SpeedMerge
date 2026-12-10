#!/bin/zsh
# Builds a universal (Apple silicon + Intel) SpeedMerge.app in this folder.
#   ./build.sh          build SpeedMerge.app
#   ./build.sh --dmg    also package dist/SpeedMerge-<version>.dmg and .zip
#   ./build.sh --stage <absolute directory>    stage an unsigned app for release signing
set -euo pipefail
cd "$(dirname "$0")"

APP="SpeedMerge.app"
case "${1:-}" in
  --stage)
    if [[ $# != 2 || "$2" != /* || ! -d "$2" || -e "$2/$APP" || -L "$2/$APP" ]]; then
      echo "Use --stage with an existing absolute directory that has no $APP." >&2
      exit 2
    fi
    APP="$2/$APP"
    ;;
  ""|--dmg)
    ;;
  *)
    echo "Usage: $0 [--dmg | --stage <absolute directory>]" >&2
    exit 2
    ;;
esac

ARCHS=(--arch arm64 --arch x86_64)
swift build -c release $ARCHS
BIN="$(swift build -c release $ARCHS --show-bin-path)/SpeedMerge"

if [[ "${1:-}" != "--stage" ]]; then
  rm -rf "$APP"
fi
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN" "$APP/Contents/MacOS/SpeedMerge"
cp Resources/Info.plist "$APP/Contents/Info.plist"

# App icon
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
ICONSET="$WORK/AppIcon.iconset"
mkdir -p "$ICONSET"
swift scripts/make-icon.swift "$ICONSET/icon_512x512@2x.png"
for s in 16 32 128 256 512; do
  sips -z $s $s "$ICONSET/icon_512x512@2x.png" --out "$ICONSET/icon_${s}x${s}.png" >/dev/null
  sips -z $((s*2)) $((s*2)) "$ICONSET/icon_512x512@2x.png" --out "$ICONSET/icon_${s}x${s}@2x.png" >/dev/null
done
iconutil -c icns "$ICONSET" -o "$APP/Contents/Resources/AppIcon.icns"

if [[ "${1:-}" == "--stage" ]]; then
  echo "Staged $APP"
  exit 0
fi

codesign --force --sign - "$APP"
echo "Built $(pwd)/$APP"

if [[ "${1:-}" == "--dmg" ]]; then
  VERSION="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' Resources/Info.plist)"
  mkdir -p dist
  STAGE="$WORK/SpeedMerge"
  mkdir -p "$STAGE"
  ditto "$APP" "$STAGE/$APP"
  ln -s /Applications "$STAGE/Applications"
  rm -f "dist/SpeedMerge-$VERSION.dmg" "dist/SpeedMerge-$VERSION.zip"
  hdiutil create -quiet -volname "SpeedMerge $VERSION" -srcfolder "$STAGE" -fs HFS+ -format UDZO "dist/SpeedMerge-$VERSION.dmg"
  ditto -c -k --keepParent "$APP" "dist/SpeedMerge-$VERSION.zip"
  echo "Packaged $(pwd)/dist/SpeedMerge-$VERSION.dmg and .zip"
fi
