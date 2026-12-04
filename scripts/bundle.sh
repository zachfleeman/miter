#!/bin/bash
# Build build/Miter.app (menu bar only, no Dock icon).
# Signing: with the "macwm local signing" identity if it's in the keychain (a
# stable identity keeps the Accessibility grant across rebuilds), else ad hoc
# (macOS then drops the grant on every rebuild). MITER_SIGN_IDENTITY overrides.
set -euo pipefail
cd "$(dirname "$0")/.."
swift build -c release
APP=build/Miter.app
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp Resources/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"   # scripts/make-icon.swift draws it
cp .build/release/miter "$APP/Contents/MacOS/miter"
cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleIdentifier</key><string>dev.miter</string>
    <key>CFBundleName</key><string>Miter</string>
    <key>CFBundleDisplayName</key><string>Miter</string>
    <key>CFBundleExecutable</key><string>miter</string>
    <key>CFBundlePackageType</key><string>APPL</string>
    <key>CFBundleIconFile</key><string>AppIcon</string>
    <key>CFBundleShortVersionString</key><string>0.1</string>
    <key>CFBundleVersion</key><string>$(git rev-list --count HEAD 2>/dev/null || echo 1)</string>
    <key>LSMinimumSystemVersion</key><string>13.0</string>
    <key>LSUIElement</key><true/>
</dict>
</plist>
PLIST
identities=$(security find-identity -p codesigning)   # not piped into grep -q: with pipefail that can fail
if [ -z "${MITER_SIGN_IDENTITY:-}" ] && [[ "$identities" == *'"macwm local signing"'* ]]; then
    MITER_SIGN_IDENTITY="macwm local signing"
fi
codesign --force --sign "${MITER_SIGN_IDENTITY:--}" --identifier dev.miter "$APP"
echo "built $APP (signed: ${MITER_SIGN_IDENTITY:-ad hoc})"
