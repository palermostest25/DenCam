#!/bin/sh
# Installs the pinned XcodeGen into tools/.xcodegen and verifies its checksum.
set -eu
cd "$(dirname "$0")/.."
v=2.48.0 sum=620c9f0dc10849f94728ab5df52d225ebab8187439dd6fee1925e59e80dff892
[ -x tools/.xcodegen/bin/xcodegen ] && exit 0
t=$(mktemp -d)
curl -fsSL -o "$t/x.zip" "https://github.com/yonaskolb/XcodeGen/releases/download/$v/xcodegen.zip"
echo "$sum  $t/x.zip" | shasum -a 256 -c -
unzip -q "$t/x.zip" -d "$t"
rm -rf tools/.xcodegen && mv "$t/xcodegen" tools/.xcodegen && rm -rf "$t"
