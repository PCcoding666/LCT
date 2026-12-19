#!/bin/sh
# Release-sign an app bundle with a Developer ID identity.
#
# Usage: sign-app.sh <path/to/App.app>
#
# Contract:
#   - LCT_SIGN_IDENTITY must be a non-empty signing identity (Developer ID).
#   - Signs with hardened runtime (--options runtime), a secure timestamp
#     (--timestamp), and the canonical LCTMac.entitlements.
#   - Strictly verifies the resulting signature.
#   - No ad-hoc fallback: any failure aborts with a non-zero exit.
set -eu

if [ "$#" -ne 1 ]; then
    echo "sign-app.sh: error: expected exactly one argument (app bundle path), got $#" >&2
    exit 1
fi

APP="$1"

if [ -z "${LCT_SIGN_IDENTITY:-}" ]; then
    {
        echo "sign-app.sh: error: LCT_SIGN_IDENTITY is not set; a signing identity is required."
        echo
        echo "  Release builds: set it to your Developer ID Application identity, e.g."
        echo "    export LCT_SIGN_IDENTITY=\"Developer ID Application: Name (TEAMID)\""
        echo
        echo "  Local builds: an Apple Development certificate also works. If your"
        echo "  keychain holds several certificates with the same name, use the"
        echo "  certificate's 40-character SHA-1 hash instead."
        echo
        echo "  Example (add it to ~/.zshrc to make it permanent):"
        echo "    export LCT_SIGN_IDENTITY=<SHA-1 or identity name>"
        echo
        echo "Available signing identities:"
        security find-identity -v -p codesigning >&2 || true
    } >&2
    exit 1
fi

if [ "$LCT_SIGN_IDENTITY" = "-" ]; then
    echo "sign-app.sh: ad-hoc signing cannot retain capture permissions" >&2
    exit 1
fi

if [ ! -d "$APP" ]; then
    echo "sign-app.sh: error: app bundle not found: $APP" >&2
    exit 1
fi

SCRIPT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
PACKAGE_DIR=$(dirname "$SCRIPT_DIR")
ENTITLEMENTS="$PACKAGE_DIR/LCTMac/LCTMac.entitlements"

if [ ! -f "$ENTITLEMENTS" ]; then
    echo "sign-app.sh: error: entitlements not found: $ENTITLEMENTS" >&2
    exit 1
fi

# Secure timestamp is required for notarized release builds. Local development
# on a network where Apple's timestamp server is unreachable can opt out with
# LCT_SIGN_NO_TIMESTAMP=1; the resulting signature is NOT distributable.
TIMESTAMP_FLAG="--timestamp"
if [ "${LCT_SIGN_NO_TIMESTAMP:-0}" = "1" ]; then
    TIMESTAMP_FLAG=""
    echo "sign-app.sh: warning: LCT_SIGN_NO_TIMESTAMP=1 — signing without a secure timestamp (local dev only, not for distribution)" >&2
fi

# Sign nested code bundles (e.g. the MLX Metal shader bundle) before the
# outer app seal; the outer signature does not re-sign nested code.
for NESTED in "$APP/Contents/Frameworks/"*.framework "$APP/Contents/Resources/"*.bundle; do
    [ -d "$NESTED" ] || continue
    if ! codesign --force \
        --sign "$LCT_SIGN_IDENTITY" \
        --options runtime \
        $TIMESTAMP_FLAG \
        "$NESTED"; then
        echo "sign-app.sh: error: codesign failed for nested bundle '$NESTED'" >&2
        exit 1
    fi
done

if ! codesign --force \
    --sign "$LCT_SIGN_IDENTITY" \
    --options runtime \
    $TIMESTAMP_FLAG \
    --entitlements "$ENTITLEMENTS" \
    "$APP"; then
    echo "sign-app.sh: error: codesign failed for $APP with identity '$LCT_SIGN_IDENTITY'" >&2
    exit 1
fi

if ! codesign --verify --strict --deep --verbose=2 "$APP"; then
    echo "sign-app.sh: error: strict signature verification failed for $APP" >&2
    exit 1
fi

echo "sign-app.sh: signed $APP with '$LCT_SIGN_IDENTITY' and verified"
