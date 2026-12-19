#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
if (( $(sw_vers -productVersion | cut -d. -f1) < 15 )); then
    echo 'macOS 15 or later is required.' >&2
    exit 1
fi
xcodebuild -version
swift --version
if ! xcrun --find metal >/dev/null 2>&1; then
    echo 'Install the Metal compiler with xcodebuild -downloadComponent MetalToolchain.' >&2
    exit 1
fi
exec ./Scripts/dev-run.sh --no-launch
