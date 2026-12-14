#!/bin/bash
# Archive the native App Store target locally. --check uses ad hoc signing for CI.
set -euo pipefail
cd "$(dirname "$0")/.."

version=$(cat VERSION)
build=${BUILD_NUMBER:?Set BUILD_NUMBER to a unique positive integer}
[[ "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ && "$build" =~ ^[1-9][0-9]*$ ]] || {
    echo "Invalid VERSION or BUILD_NUMBER" >&2
    exit 2
}
settings=()
case "${1:-}" in
    --check)
        settings+=(CODE_SIGN_STYLE=Manual CODE_SIGN_IDENTITY=- DEVELOPMENT_TEAM=)
        kind=local-check
        ;;
    "")
        settings+=("DEVELOPMENT_TEAM=${DEVELOPMENT_TEAM:?Set DEVELOPMENT_TEAM for local Xcode signing}")
        kind=distribution
        ;;
    *) echo "Usage: archive-app-store.sh [--check]" >&2; exit 2 ;;
esac
output="$PWD/.build/app-store/$kind"
archive="$output/LCTMac-$version-$build.xcarchive"
xcodebuild archive -project LCTMacStore.xcodeproj -scheme LCTMacStore \
    -configuration Release -destination 'generic/platform=macOS' \
    -derivedDataPath "$output/DerivedData" -archivePath "$archive" \
    "MARKETING_VERSION=$version" "CURRENT_PROJECT_VERSION=$build" \
    "PRODUCT_BUNDLE_IDENTIFIER=${LCT_STORE_BUNDLE_ID:-com.lct.mac}" "${settings[@]}"
app="$archive/Products/Applications/LCTMac.app"
codesign --verify --strict --deep "$app"
if [[ "$kind" == local-check ]]; then
    codesign -d --entitlements - --xml "$app" | python3 -c '
import plistlib, sys
signed = plistlib.loads(sys.stdin.buffer.read())
expected = {
    "com.apple.security.app-sandbox": True,
    "com.apple.security.device.microphone": True,
    "com.apple.security.device.audio-input": True,
}
if signed != expected:
    sys.exit("Unexpected capabilities in the signed Store app")
'
fi
echo "Local archive: $archive"
