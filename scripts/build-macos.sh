#!/bin/sh
# Builds the universal Studio app and its disk image: build/macos/DenCam Studio.app and dist/*.dmg.
# Set MACOS_IDENTITY to a "Developer ID Application" identity to sign, and NOTARY_KEY (path to .p8),
# NOTARY_KEY_ID and NOTARY_ISSUER to notarise. Without them the app is signed for local use only.
set -eu
cd "$(dirname "$0")/.."
./scripts/install-xcodegen.sh
version=$(cat VERSION) build=$(git rev-list --count HEAD) out=build/macos app="build/macos/DenCam Studio.app"
tools/.xcodegen/bin/xcodegen generate --quiet --spec apps/macos-studio/project.yml
xcodebuild build -quiet -project apps/macos-studio/DenCamStudio.xcodeproj -scheme "DenCam Studio" -configuration Release -destination "generic/platform=macOS" \
  -derivedDataPath build/dd-macos DENCAM_VERSION="$version" DENCAM_BUILD="$build" SYMROOT="$PWD/build/macos-products"
rm -rf "$out" && mkdir -p "$out" dist
ditto "build/macos-products/Release/DenCam Studio.app" "$app"
if [ -n "${MACOS_IDENTITY:-}" ]; then
  codesign --force --options runtime --timestamp --entitlements apps/macos-studio/Generated/DenCamStudio.entitlements --sign "$MACOS_IDENTITY" "$app"
fi
codesign --verify --strict --deep "$app"
lipo -archs "$app/Contents/MacOS/DenCam Studio" | grep -q arm64 && lipo -archs "$app/Contents/MacOS/DenCam Studio" | grep -q x86_64
stage=$(mktemp -d)
ditto "$app" "$stage/DenCam Studio.app" && ln -s /Applications "$stage/Applications"
dmg="dist/DenCamStudio-$version-macos-universal.dmg"
rm -f "$dmg"
hdiutil create -quiet -volname "DenCam Studio" -srcfolder "$stage" -format UDZO "$dmg"
rm -rf "$stage"
if [ -n "${MACOS_IDENTITY:-}" ] && [ -n "${NOTARY_KEY:-}" ]; then
  codesign --timestamp --sign "$MACOS_IDENTITY" "$dmg"
  xcrun notarytool submit "$dmg" --key "$NOTARY_KEY" --key-id "$NOTARY_KEY_ID" --issuer "$NOTARY_ISSUER" --wait
  xcrun stapler staple "$dmg"
fi
echo "$dmg"
