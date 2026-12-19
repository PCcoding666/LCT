#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
app="${1:-LCTMac.app}"
if [[ ! -d "$app/Contents" ]]; then
    echo 'Build the signed bundle with ./Scripts/dev-run.sh --no-launch first.' >&2
    exit 1
fi
codesign --verify --deep --strict "$app"
plutil -extract CFBundleIdentifier raw "$app/Contents/Info.plist"
for key in NSAudioCaptureUsageDescription NSMicrophoneUsageDescription NSSpeechRecognitionUsageDescription; do
    plutil -extract "$key" raw "$app/Contents/Info.plist"
done
echo 'Check the selected input in System Settings → Privacy & Security. System audio can require consent during playback.'
