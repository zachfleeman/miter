#!/bin/bash
# Build a release of Miter: universal app, signed with the Developer ID,
# notarized and stapled, zipped, and the Homebrew cask written for it.
#
#   scripts/release.sh 0.1.0
#
# Needs (once):
#   - a "Developer ID Application" certificate in the keychain
#   - notarization credentials stored as a keychain profile:
#       xcrun notarytool store-credentials miter-notary --apple-id <you> --team-id <TEAM>
#   - MITER_REPO=<github-user>/miter (for the download URL in the cask)
# MITER_SKIP_NOTARIZE=1 builds and zips without notarizing (to try the script).
#
# Then: commit Casks/miter.rb, tag v<version>, push, and create the GitHub release with
# dist/Miter-<version>.zip. The repo is its own tap:
#   brew tap zachfleeman/miter https://github.com/zachfleeman/miter && brew trust zachfleeman/miter && brew install --cask miter
set -euo pipefail
cd "$(dirname "$0")/.."
VERSION=${1:?usage: scripts/release.sh <version, e.g. 0.1.0>}
[[ $VERSION =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || { echo "version like 0.1.5 (no v)"; exit 1; }
REPO=${MITER_REPO:?set MITER_REPO=<github-user>/miter}
PROFILE=${MITER_NOTARY_PROFILE:-miter-notary}

[ -z "$(git status --porcelain)" ] || { echo "commit or stash your changes first"; exit 1; }
git rev-parse -q --verify "refs/tags/v$VERSION" >/dev/null && { echo "v$VERSION is already tagged"; exit 1; }

identities=$(security find-identity -v -p codesigning)
if [ -z "${MITER_SIGN_IDENTITY:-}" ]; then
    MITER_SIGN_IDENTITY=$(printf '%s\n' "$identities" | sed -n '/Developer ID Application/{s/.*"\(Developer ID Application: [^"]*\)".*/\1/p;q;}')
fi
[ -n "$MITER_SIGN_IDENTITY" ] || { echo "no 'Developer ID Application' certificate in the keychain"; exit 1; }

MITER_BUNDLE_ID=dev.miter MITER_VERSION=$VERSION MITER_UNIVERSAL=1 MITER_HARDENED=1 MITER_SIGN_IDENTITY=$MITER_SIGN_IDENTITY scripts/bundle.sh
APP=build/Miter.app
codesign --verify --strict --deep --verbose=2 "$APP"
lipo -archs "$APP/Contents/MacOS/miter"

mkdir -p dist
ZIP=dist/Miter-$VERSION.zip
rm -f "$ZIP"
# Strip xattrs and omit AppleDouble (`._*`) resource forks: Homebrew extracts `.zip` casks with
# `unzip`, which writes `._*` files into the app bundle and breaks sealed-resource code signatures.
xattr -cr "$APP"
ditto -c -k --norsrc --noextattr --keepParent "$APP" "$ZIP"
if [ "${MITER_SKIP_NOTARIZE:-0}" != 1 ]; then
    xcrun notarytool submit "$ZIP" --keychain-profile "$PROFILE" --wait
    xcrun stapler staple "$APP"
    spctl --assess --type execute --verbose=2 "$APP"
    xattr -cr "$APP"
    rm -f "$ZIP"
    ditto -c -k --norsrc --noextattr --keepParent "$APP" "$ZIP"   # again, with the stapled ticket
fi

# Verify the exact archive Homebrew extracts (`unzip`, not `ditto`) passes codesign + Gatekeeper.
VERIFY_DIR=$(mktemp -d)
trap 'rm -rf "$VERIFY_DIR"' EXIT
unzip -q "$ZIP" -d "$VERIFY_DIR"
if unzip -Z1 "$ZIP" | grep -q '/\._'; then
    echo "error: release zip contains AppleDouble ._* entries" >&2
    exit 1
fi
codesign --verify --strict --deep --verbose=2 "$VERIFY_DIR/Miter.app"
if [ "${MITER_SKIP_NOTARIZE:-0}" != 1 ]; then
    xcrun stapler validate "$VERIFY_DIR/Miter.app"
    spctl --assess --type execute --verbose=2 "$VERIFY_DIR/Miter.app"
fi

SHA=$(shasum -a 256 "$ZIP" | cut -d' ' -f1)
mkdir -p Casks
sed -e "s/@VERSION@/$VERSION/" -e "s/@SHA256@/$SHA/" -e "s#@REPO@#$REPO#g" packaging/homebrew/miter.rb > Casks/miter.rb
echo
echo "built $ZIP ($SHA)"
echo "next: git commit Casks/miter.rb, git tag v$VERSION, git push --tags,"
echo "      gh release create v$VERSION $ZIP --title \"Miter $VERSION\""
