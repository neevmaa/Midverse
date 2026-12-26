#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
if ! command -v xcodebuild >/dev/null || [[ "$(uname -s)" != "Darwin" ]]; then
  echo "This requires macOS and Xcode with its iOS SDK." >&2
  exit 1
fi
echo "Building for real iPhone/iPad hardware with the installed iOS SDK."
xcodebuild -project TAAW.xcodeproj -scheme TAAW -configuration Release \
  -sdk iphoneos -destination 'generic/platform=iOS' -derivedDataPath build/DerivedData \
  CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO build
app="build/DerivedData/Build/Products/Release-iphoneos/TAAW.app"
[[ -f "$app/TAAW" && -f "$app/NativeAssets/dettato/transcriber.onnx" && -f "$app/NativeAssets/separator/vocals.onnx" ]] || { echo "Incomplete app bundle." >&2; exit 1; }
mkdir -p build/ipa/Payload
rm -rf build/ipa/Payload/TAAW.app
ditto "$app" build/ipa/Payload/TAAW.app
rm -f build/midiverse.ipa
(cd build/ipa && /usr/bin/zip -qry ../midiverse.ipa Payload)
echo "Created build/midiverse.ipa. It must be signed with a valid provisioning profile and certificate before installation."
