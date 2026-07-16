#!/bin/bash
# Assemble the hearingaid binary into a signed .app bundle.
# A .app bundle (not a bare CLI binary) is REQUIRED for macOS to fire the
# system-audio-capture TCC prompt (SystemAudioCaptureRequests). Without it the
# Core Audio process tap silently returns all-zero buffers.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
CONFIG="${1:-debug}"
BIN="$ROOT/.build/$CONFIG/hearingaid"
APP="$ROOT/dist/hearingaid.app"

[ -f "$BIN" ] || { echo "binary not found: $BIN (run: swift build)"; exit 1; }

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS"

cat > "$APP/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleExecutable</key>
    <string>hearingaid</string>
    <key>CFBundleIdentifier</key>
    <string>com.hearingaid.daemon</string>
    <key>CFBundleName</key>
    <string>hearingaid</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>0.1</string>
    <key>CFBundleVersion</key>
    <string>1</string>
    <key>LSMinimumSystemVersion</key>
    <string>14.4</string>
    <key>LSUIElement</key>
    <true/>
    <key>NSMicrophoneUsageDescription</key>
    <string>hearingaid captures your microphone for meeting transcription.</string>
    <key>NSAudioCaptureUsageDescription</key>
    <string>hearingaid captures system audio for meeting transcription.</string>
</dict>
</plist>
PLIST

cp "$BIN" "$APP/Contents/MacOS/hearingaid"
codesign --force --deep --sign - --identifier com.hearingaid.daemon "$APP"
codesign -dv "$APP" 2>&1 | grep -iE "Identifier|Signature" || true
echo "built: $APP"
echo "run:   $APP/Contents/MacOS/hearingaid install"
