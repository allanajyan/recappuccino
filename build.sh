#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
app="${MOCHA_APP_PATH:-$PWD/Mocha Minutes by The Geekly Gal.app}"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
cp Info.plist "$app/Contents/Info.plist"
cp notes.py "$app/Contents/Resources/notes.py"
export MACOSX_DEPLOYMENT_TARGET=15.0
xcrun swiftc -swift-version 5 -parse-as-library MeetingNotes.swift -o "$app/Contents/MacOS/MeetingNotes"
codesign --force --sign - "$app"
if [[ "${MOCHA_NO_OPEN:-0}" != "1" ]]; then open "$app"; fi
