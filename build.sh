#!/bin/zsh
# Builds "Local Transcriber.app" into ./build. No network, no installs.
set -euo pipefail
HERE="${0:A:h}"
APP="$HERE/build/Local Transcriber.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"

swiftc -O -swift-version 5 -parse-as-library -target x86_64-apple-macos13.0 \
  "$HERE/app/LocalTranscriber.swift" -o "$APP/Contents/MacOS/LocalTranscriber"

cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleName</key><string>Local Transcriber</string>
  <key>CFBundleDisplayName</key><string>Local Transcriber</string>
  <key>CFBundleIdentifier</key><string>local.jonty.localtranscriber</string>
  <key>CFBundleExecutable</key><string>LocalTranscriber</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>1.0</string>
  <key>CFBundleVersion</key><string>1</string>
  <key>LSMinimumSystemVersion</key><string>13.0</string>
  <key>NSHighResolutionCapable</key><true/>
  <key>CFBundleDocumentTypes</key><array><dict>
    <key>CFBundleTypeName</key><string>Media</string>
    <key>CFBundleTypeRole</key><string>Viewer</string>
    <key>LSHandlerRank</key><string>Alternate</string>
    <key>LSItemContentTypes</key><array>
      <string>public.mpeg-4</string><string>com.apple.quicktime-movie</string><string>org.matroska.mkv</string>
      <string>public.avi</string><string>public.mp3</string><string>com.microsoft.waveform-audio</string>
      <string>com.apple.m4a-audio</string><string>public.audiovisual-content</string>
    </array></dict></array>
  <key>LTProjectDir</key><string>$HERE</string>
</dict></plist>
PLIST

codesign --force --sign - "$APP" >/dev/null
echo "Built: $APP"
