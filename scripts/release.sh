#!/bin/bash
# Builds a public Tappo release on this Mac and, with --publish, puts it on
# GitHub: Developer ID signature, Apple notarization, Sparkle EdDSA signature
# and appcast.xml attached to the release (the app reads
# releases/latest/download/appcast.xml).
#
#   scripts/release.sh 0.2.0            # build, sign, notarize, appcast in dist/
#   scripts/release.sh 0.2.0 --publish  # also tag v0.2.0 and create the release
#
# Once, beforehand:
#   xcrun notarytool store-credentials tappo-notary --apple-id <id> --team-id <team>
# The Sparkle private key stays in the login Keychain (account "tappo").
# Releases are built on Valerio's Mac and carry app/LocalAssets (the icon and
# the chat background, never in git) when it is there, as his own copy does;
# TAPPO_PUBLIC=1 here builds with Tappo's own icon instead. CI never has them.
set -euo pipefail
cd "$(dirname "$0")/.."

VERSION="${1:?version, e.g. 0.2.0}"
PUBLISH="${2:-}"
BUILD_NUMBER="$(git rev-list --count HEAD)"
IDENTITY="${TAPPO_SIGN_IDENTITY:-Developer ID Application}"
TEAM="${TAPPO_TEAM:-$(security find-identity -v -p codesigning | grep "$IDENTITY" | head -1 | sed -E 's/.*\(([A-Z0-9]{10})\)".*/\1/')}"
NOTARY_PROFILE="${TAPPO_NOTARY_PROFILE:-tappo-notary}"
REPO="valerioceniccola/tappo"
DIST="dist/$VERSION"

./scripts/build-core.sh
(cd app && xcodegen generate)
xcodebuild -project app/Tappo.xcodeproj -scheme Tappo -configuration Release \
  -derivedDataPath build/release ARCHS="arm64 x86_64" ONLY_ACTIVE_ARCH=NO \
  MARKETING_VERSION="$VERSION" CURRENT_PROJECT_VERSION="$BUILD_NUMBER" TAPPO_PUBLIC="${TAPPO_PUBLIC:-0}" \
  CODE_SIGN_IDENTITY="$IDENTITY" DEVELOPMENT_TEAM="$TEAM" CODE_SIGN_INJECT_BASE_ENTITLEMENTS=NO OTHER_CODE_SIGN_FLAGS="--timestamp" build

APP=build/release/Build/Products/Release/Tappo.app
# The icon must be the one meant for this build: the local one when there
# is one (and TAPPO_PUBLIC is not set), else Tappo's own.
ICON=app/Icon/AppIcon.icns
if [ "${TAPPO_PUBLIC:-0}" != "1" ] && [ -f app/LocalAssets/AppIcon.icns ]; then ICON=app/LocalAssets/AppIcon.icns; fi
if ! cmp -s "$APP/Contents/Resources/AppIcon.icns" "$ICON"; then
  echo "The app's icon is not $ICON: stop." >&2; exit 1
fi
# Sparkle's helpers come signed by Sparkle: sign them again with ours, inside
# out, as Sparkle's docs say, then the app with its entitlements.
SPARKLE="$APP/Contents/Frameworks/Sparkle.framework/Versions/B"
sign() { codesign --force --sign "$IDENTITY" --options runtime --timestamp "$@"; }
sign "$SPARKLE/XPCServices/Installer.xpc"
sign --preserve-metadata=entitlements "$SPARKLE/XPCServices/Downloader.xpc"
sign "$SPARKLE/Autoupdate"
sign "$SPARKLE/Updater.app"
sign "$APP/Contents/Frameworks/Sparkle.framework"
sign --entitlements app/Tappo/Tappo.entitlements "$APP"
codesign --verify --deep --strict "$APP"

rm -rf "$DIST" && mkdir -p "$DIST"
ZIP="$DIST/Tappo-$VERSION.zip"
ditto -c -k --keepParent "$APP" "$ZIP"
xcrun notarytool submit "$ZIP" --keychain-profile "$NOTARY_PROFILE" --wait
xcrun stapler staple "$APP"
rm "$ZIP" && ditto -c -k --keepParent "$APP" "$ZIP"

SPARKLE_BIN="$(ls -d build/release/SourcePackages/artifacts/*/Sparkle/bin | head -1)"
"$SPARKLE_BIN/generate_appcast" --account tappo \
  --download-url-prefix "https://github.com/$REPO/releases/download/v$VERSION/" \
  -o "$DIST/appcast.xml" "$DIST"

echo "Ready in $DIST"
if [ "$PUBLISH" = "--publish" ]; then
  git tag "v$VERSION"
  git push origin "v$VERSION"
  gh release create "v$VERSION" "$ZIP" "$DIST/appcast.xml" --repo "$REPO" \
    --title "Tappo $VERSION" --generate-notes
fi
