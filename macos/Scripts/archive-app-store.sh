#!/bin/bash
# Create a local macOS App Store archive. --check uses a separate ad hoc app identity.
set -euo pipefail
cd "$(dirname "$0")/.."

settings=()
case "$#:${1:-}" in
    1:--check)
        settings+=(CODE_SIGN_STYLE=Manual CODE_SIGN_IDENTITY=- DEVELOPMENT_TEAM=)
        bundle_id=com.lct.mac.storecheck
        kind=local-check
        ;;
    0:)
        settings+=("DEVELOPMENT_TEAM=${DEVELOPMENT_TEAM:?Set DEVELOPMENT_TEAM for Xcode signing}")
        bundle_id=${LCT_STORE_BUNDLE_ID:-com.lct.mac}
        kind=distribution
        ;;
    *)
        echo "Usage: archive-app-store.sh [--check]" >&2
        exit 2
        ;;
esac

version=$(cat VERSION)
build=${BUILD_NUMBER:?Set BUILD_NUMBER to a positive integer}
if [[ ! "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ || ! "$build" =~ ^[1-9][0-9]*$ ]]; then
    echo "VERSION must be major.minor.patch and BUILD_NUMBER must be a positive integer." >&2
    exit 2
fi

output="$PWD/.build/app-store/$kind"
archive="$output/LCTMac-$version-$build.xcarchive"
xcodebuild archive -project LCTMacStore.xcodeproj -scheme LCTMacStore \
    -configuration Release -destination 'generic/platform=macOS' \
    -derivedDataPath "$output/DerivedData" -archivePath "$archive" \
    "MARKETING_VERSION=$version" "CURRENT_PROJECT_VERSION=$build" \
    "PRODUCT_BUNDLE_IDENTIFIER=$bundle_id" "${settings[@]}"

app="$archive/Products/Applications/LCTMac.app"
codesign --verify --strict --deep "$app"
entitlements=$(codesign --display --entitlements - --xml "$app")

require_entitlement() {
    local key="$1"
    local value
    value=$(printf '%s\n' "$entitlements" | plutil -extract "$key" raw -expect bool -o - - 2>/dev/null) || value=
    if [[ "$value" != true ]]; then
        echo "Missing or disabled required App Store entitlement: $key" >&2
        exit 1
    fi
}

require_entitlement 'com\.apple\.security\.app-sandbox'
require_entitlement 'com\.apple\.security\.device\.audio-input'
echo "Verified local archive: $archive"
