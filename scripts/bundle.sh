#!/bin/bash
# Build build/Miter.app (menu bar only, no Dock icon).
# Signing: with the "macwm local signing" identity if it's in the keychain (a
# stable identity keeps the Accessibility grant across rebuilds), else ad hoc
# (macOS then drops the grant on every rebuild). MITER_SIGN_IDENTITY overrides.
# MITER_UNIVERSAL=1 builds for Apple silicon and Intel; MITER_HARDENED=1 signs for
# distribution (hardened runtime + secure timestamp, as notarization requires).
set -euo pipefail
# Dev builds have their own identity, so their Accessibility grant is separate from the
# release's (macOS ties a grant to identity + signature; mixing them breaks one or the other).
BUNDLE_ID=${MITER_BUNDLE_ID:-dev.miter.dev}
cd "$(dirname "$0")/.."
VERSION=${MITER_VERSION:-$(git describe --tags --abbrev=0 --match 'v[0-9]*' 2>/dev/null | sed 's/^v//' || true)}
VERSION=${VERSION:-0.1.0}
if [ "${MITER_UNIVERSAL:-0}" = 1 ]; then
    swift build -c release --arch arm64 --arch x86_64
    BIN=$(swift build -c release --arch arm64 --arch x86_64 --show-bin-path)/miter
else
    swift build -c release
    BIN=.build/release/miter
fi
APP=build/Miter.app
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp Resources/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"   # scripts/make-icon.swift draws it
cp Resources/default-config.toml "$APP/Contents/Resources/default-config.toml"   # written on first run
cp "$BIN" "$APP/Contents/MacOS/miter"
cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleIdentifier</key><string>$BUNDLE_ID</string>
    <key>CFBundleName</key><string>Miter</string>
    <key>CFBundleDisplayName</key><string>Miter</string>
    <key>CFBundleExecutable</key><string>miter</string>
    <key>CFBundlePackageType</key><string>APPL</string>
    <key>CFBundleIconFile</key><string>AppIcon</string>
    <key>CFBundleShortVersionString</key><string>$VERSION</string>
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
SIGN_OPTS=()
[ "${MITER_HARDENED:-0}" = 1 ] && SIGN_OPTS=(--options runtime --timestamp)
xattr -cr "$APP"
codesign --force --sign "${MITER_SIGN_IDENTITY:--}" --identifier "$BUNDLE_ID" ${SIGN_OPTS[@]+"${SIGN_OPTS[@]}"} "$APP"
echo "built $APP $VERSION (signed: ${MITER_SIGN_IDENTITY:-ad hoc})"
