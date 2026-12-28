#!/bin/sh
# Builds the iPhone app. Without signing: dist/*-unsigned.ipa and the archive, both to be signed by the owner.
# With DEVELOPMENT_TEAM set (and Xcode signed in): a signed .ipa, using IOS_EXPORT (debugging, release-testing or app-store-connect).
set -eu
cd "$(dirname "$0")/.."
./scripts/install-xcodegen.sh
version=$(cat VERSION) build=$(git rev-list --count HEAD) archive=build/ios/DenCam.xcarchive
tools/.xcodegen/bin/xcodegen generate --quiet --spec apps/ios-camera/project.yml
rm -rf build/ios && mkdir -p build/ios dist
set -- archive -quiet -project apps/ios-camera/DenCam.xcodeproj -scheme DenCam -configuration Release -destination "generic/platform=iOS" -derivedDataPath build/dd-ios \
  -archivePath "$archive" DENCAM_VERSION="$version" DENCAM_BUILD="$build"
if [ -n "${DEVELOPMENT_TEAM:-}" ]; then
  xcodebuild "$@" DEVELOPMENT_TEAM="$DEVELOPMENT_TEAM" -allowProvisioningUpdates
  xcodebuild -exportArchive -quiet -archivePath "$archive" -exportOptionsPlist "apps/ios-camera/ExportOptions-${IOS_EXPORT:-debugging}.plist" -exportPath build/ios/export -allowProvisioningUpdates
  cp build/ios/export/*.ipa "dist/DenCam-$version-ios.ipa"
else
  xcodebuild "$@" CODE_SIGNING_ALLOWED=NO
  mkdir -p build/ios/Payload
  cp -R "$archive/Products/Applications/DenCam.app" build/ios/Payload/
  (cd build/ios && zip -qry "../../dist/DenCam-$version-ios-unsigned.ipa" Payload)
  (cd build/ios && zip -qry "../../dist/DenCam-$version-ios-unsigned.xcarchive.zip" DenCam.xcarchive)
fi
ls -l dist
