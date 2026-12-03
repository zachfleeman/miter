#!/bin/bash
# Build build/macwm.app (menu bar only, no Dock icon).
# Signing: with the "macwm local signing" identity if it's in the keychain (a
# stable identity keeps the Accessibility grant across rebuilds), else ad hoc
# (macOS then drops the grant on every rebuild). MACWM_SIGN_IDENTITY overrides.
set -euo pipefail
cd "$(dirname "$0")/.."
swift build -c release
APP=build/macwm.app
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS"
cp .build/release/macwm "$APP/Contents/MacOS/macwm"
cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleIdentifier</key><string>dev.macwm</string>
    <key>CFBundleName</key><string>macwm</string>
    <key>CFBundleExecutable</key><string>macwm</string>
    <key>CFBundlePackageType</key><string>APPL</string>
    <key>CFBundleShortVersionString</key><string>0.1</string>
    <key>CFBundleVersion</key><string>$(git rev-list --count HEAD 2>/dev/null || echo 1)</string>
    <key>LSMinimumSystemVersion</key><string>13.0</string>
    <key>LSUIElement</key><true/>
</dict>
</plist>
PLIST
identities=$(security find-identity -p codesigning)   # not piped into grep -q: with pipefail that can fail
if [ -z "${MACWM_SIGN_IDENTITY:-}" ] && [[ "$identities" == *'"macwm local signing"'* ]]; then
    MACWM_SIGN_IDENTITY="macwm local signing"
fi
codesign --force --sign "${MACWM_SIGN_IDENTITY:--}" --identifier dev.macwm "$APP"
echo "built $APP (signed: ${MACWM_SIGN_IDENTITY:-ad hoc})"
