#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
if ! command -v xcodebuild >/dev/null; then
  echo 'Xcode and its iOS SDK are required on macOS.' >&2
  exit 1
fi
mkdir -p build
xcodebuild -project Spotishit.xcodeproj -scheme Spotishit -configuration Release \
  -sdk iphoneos -destination 'generic/platform=iOS' -derivedDataPath "$PWD/build/DerivedData" \
  CODE_SIGNING_ALLOWED=NO build
stage=$(mktemp -d)
trap 'rm -rf "$stage"' EXIT
mkdir -p "$stage/Payload"
cp -R build/DerivedData/Build/Products/Release-iphoneos/Spotishit.app "$stage/Payload/"
rm -f build/Spotishit-unsigned.ipa
(cd "$stage" && /usr/bin/zip -qr "$OLDPWD/build/Spotishit-unsigned.ipa" Payload)
echo "Created $PWD/build/Spotishit-unsigned.ipa (sign with your sideloading tool before installation)"
