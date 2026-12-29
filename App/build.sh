#!/bin/bash
# Builds Lastest.fm.app.
#
# Usage: ./build.sh [output folder]     (default: ../build)
#
# CODESIGN_IDENTITY                     sign with this identity and the hardened runtime. Without it the app is signed ad
#                                       hoc: fine on this Mac, not for giving to others.
# LASTFM_API_KEY, LASTFM_API_SECRET     compile in a Last.fm API key that all users of this build share. Without them the
#                                       app asks each user for a key. Anybody with the app can dig the key out of it.
set -euo pipefail
OUT="${1:-}"
if [ -n "$OUT" ]; then mkdir -p "$OUT"; OUT="$(cd "$OUT" && pwd)"; fi
cd "$(dirname "$0")"
OUT="${OUT:-../build}"

VERSION="0.1.3.1"
APP="$OUT/Lastest.fm.app"
BUNDLE_ID="fm.lastest.app"

GENERATED="Sources/ViewerCore/Generated"
if [ -n "${LASTFM_API_KEY:-}" ] || [ -n "${LASTFM_API_SECRET:-}" ]; then
  # Letters and numbers only, so nothing in them can become code. Never print the values.
  for value in "${LASTFM_API_KEY:-}" "${LASTFM_API_SECRET:-}"; do
    [[ "$value" =~ ^[0-9A-Za-z]{16,64}$ ]] || {
      echo "Set both LASTFM_API_KEY and LASTFM_API_SECRET (letters and numbers only), or neither:" >&2
      echo "  env -u LASTFM_API_KEY -u LASTFM_API_SECRET ./build.sh" >&2
      exit 1
    }
  done
  mkdir -p "$GENERATED"
  (umask 077; cat > "$GENERATED/GeneratedKey.swift" <<SWIFT
// Written by build.sh. Ignored by git: do not commit it.
enum GeneratedKey {
    static let key = "$LASTFM_API_KEY"
    static let secret = "$LASTFM_API_SECRET"
}
SWIFT
  )
  export LASTEST_SHARED_KEY=1
else
  # Replaces a key of an earlier build, so it cannot end up in this one
  mkdir -p "$GENERATED"
  echo "// Written by build.sh. This build has no shared API key." > "$GENERATED/GeneratedKey.swift"
  export LASTEST_SHARED_KEY=0
fi

swift build -c release --product LastestApp
BIN="$(swift build -c release --show-bin-path)/LastestApp"

mkdir -p "$APP/Contents/MacOS"
# Written next to the old program and then moved over it: a running copy must not change under its own feet.
cp "$BIN" "$APP/Contents/MacOS/Lastest.fm.new"
strip -rSTx "$APP/Contents/MacOS/Lastest.fm.new"  # debug information holds paths of this Mac
mv -f "$APP/Contents/MacOS/Lastest.fm.new" "$APP/Contents/MacOS/Lastest.fm"

# The icon that macOS shows in Finder and in notifications. Drawn in Icon/AppIcon.svg.
mkdir -p "$APP/Contents/Resources"
cp Icon/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"

cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleIdentifier</key><string>$BUNDLE_ID</string>
  <key>CFBundleName</key><string>Lastest.fm</string>
  <key>CFBundleDisplayName</key><string>Lastest.fm</string>
  <key>CFBundleExecutable</key><string>Lastest.fm</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleInfoDictionaryVersion</key><string>6.0</string>
  <key>CFBundleShortVersionString</key><string>$VERSION</string>
  <key>CFBundleVersion</key><string>1</string>
  <key>CFBundleDevelopmentRegion</key><string>en</string>
  <key>LSMinimumSystemVersion</key><string>14.0</string>
  <key>LSUIElement</key><true/>
  <key>NSAppleEventsUsageDescription</key><string>Lastest.fm reads cover art and play counts from Music.</string>
  <key>NSHighResolutionCapable</key><true/>
</dict>
</plist>
PLIST

if [ -n "${CODESIGN_IDENTITY:-}" ]; then
  # The hardened runtime blocks questions to other apps, such as Music, unless the entitlement is there.
  codesign --force --options runtime --timestamp --entitlements Lastest.entitlements \
    --sign "$CODESIGN_IDENTITY" --identifier "$BUNDLE_ID" "$APP"
else
  codesign --force --sign - --identifier "$BUNDLE_ID" "$APP"
fi
codesign --verify --strict "$APP"
echo "Built $(cd "$OUT" && pwd)/Lastest.fm.app"
