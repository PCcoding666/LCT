#!/bin/bash
# Package LCTMac as a proper .app bundle.
# Running the bare SPM executable makes TCC attribute permission requests to the
# launching app (Terminal/Claude/etc.), which crashes with SIGABRT when that app
# lacks the usage descriptions. A real bundle owns its own TCC identity.
set -euo pipefail
cd "$(dirname "$0")"

swift build -c release
BIN_PATH=$(swift build -c release --show-bin-path)

APP=LCTMac.app
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN_PATH/LCTMac" "$APP/Contents/MacOS/LCTMac"
# MLX (Qwen3-ASR engine) loads its Metal shader library from this SwiftPM
# resource bundle at runtime; without it the engine cannot start.
cp -R "$BIN_PATH/mlx-swift_Cmlx.bundle" "$APP/Contents/Resources/mlx-swift_Cmlx.bundle"
cp LCTMac/Info.plist "$APP/Contents/Info.plist"
cp LCTMac/Resources/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"
cp -R LCTMac/Resources/Licenses "$APP/Contents/Resources/Licenses"
cp ../LICENSE "$APP/Contents/Resources/Licenses/LCT-Apache-2.0.txt"

# b11960's XCFramework contains a dynamic macOS framework. SwiftPM links it,
# but this hand-built .app must embed it explicitly rather than use .build paths.
FRAMEWORK=$(find .build/artifacts -path '*/macos-arm64_x86_64/llama.framework' -type d -print -quit)
if [ -z "$FRAMEWORK" ]; then
    echo "package-app.sh: macOS llama.framework is missing from the pinned runtime artifact" >&2
    exit 1
fi
mkdir -p "$APP/Contents/Frameworks"
ditto "$FRAMEWORK" "$APP/Contents/Frameworks/llama.framework"
# Require the expected in-bundle install name and executable rpath before signing.
otool -L "$APP/Contents/MacOS/LCTMac" | grep -F '@rpath/llama.framework/' > /dev/null
otool -l "$APP/Contents/MacOS/LCTMac" | grep -F '@executable_path/../Frameworks' > /dev/null

# Stamp version from the manually maintained VERSION file (or RELEASE_VERSION
# env var) plus integer BUILD_NUMBER, so builds are distinguishable.
Scripts/version-stamp.sh "$APP/Contents/Info.plist"
RELEASE_VERSION=$(plutil -extract CFBundleShortVersionString raw "$APP/Contents/Info.plist")
BUILD_NUMBER=$(plutil -extract CFBundleVersion raw "$APP/Contents/Info.plist")

# Release signing goes exclusively through Scripts/sign-app.sh: Developer ID
# identity from LCT_SIGN_IDENTITY, hardened runtime, secure timestamp,
# canonical entitlements, and strict verification. No ad-hoc fallback.
Scripts/sign-app.sh "$APP"
echo "Packaged $APP $RELEASE_VERSION ($BUILD_NUMBER), signed as '$LCT_SIGN_IDENTITY' — launch with: open $APP"
