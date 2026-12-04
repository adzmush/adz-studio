#!/bin/bash
# Builds "Adz Studio.app" next to this script.
set -euo pipefail
cd "$(dirname "$0")"

# Build for Apple-chip and Intel Macs, then join them into one program that runs on both.
# Both builds use the same output folder, so each result is copied out before the next build.
mkdir -p .build/universal
swift build -c release --triple arm64-apple-macosx15.0
cp "$(swift build -c release --triple arm64-apple-macosx15.0 --show-bin-path)/AdzStudio" .build/universal/AdzStudio-arm64
if [ "${ADZ_ARM_ONLY:-}" = "1" ]; then
  BIN=".build/universal/AdzStudio-arm64"
else
  swift build -c release --triple x86_64-apple-macosx15.0
  cp "$(swift build -c release --triple x86_64-apple-macosx15.0 --show-bin-path)/AdzStudio" .build/universal/AdzStudio-x86_64
  lipo -create .build/universal/AdzStudio-arm64 .build/universal/AdzStudio-x86_64 -output .build/universal/AdzStudio
  BIN=".build/universal/AdzStudio"
fi
APP="Adz Studio.app"

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN" "$APP/Contents/MacOS/Adz Studio"

# App icon
TMP="$(mktemp -d)"
"$BIN" --make-icon "$TMP/icon.png" "$PWD/Assets/logo.webp"
ICONSET="$TMP/AppIcon.iconset"
mkdir -p "$ICONSET"
for s in 16 32 128 256 512; do
  sips -z $s $s "$TMP/icon.png" --out "$ICONSET/icon_${s}x${s}.png" >/dev/null
  d=$((s * 2))
  sips -z $d $d "$TMP/icon.png" --out "$ICONSET/icon_${s}x${s}@2x.png" >/dev/null
done
iconutil -c icns "$ICONSET" -o "$APP/Contents/Resources/AppIcon.icns"
rm -rf "$TMP"

cat > "$APP/Contents/Info.plist" <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleName</key><string>Adz Studio</string>
  <key>CFBundleDisplayName</key><string>Adz Studio</string>
  <key>CFBundleIdentifier</key><string>com.adzstudio.app</string>
  <key>CFBundleExecutable</key><string>Adz Studio</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>1.0</string>
  <key>CFBundleVersion</key><string>1</string>
  <key>LSMinimumSystemVersion</key><string>15.0</string>
  <key>LSApplicationCategoryType</key><string>public.app-category.video</string>
  <key>NSHighResolutionCapable</key><true/>
  <key>NSPrincipalClass</key><string>NSApplication</string>
  <key>NSCameraUsageDescription</key><string>Adz Studio records your camera when you switch on “Record camera”.</string>
  <key>NSMicrophoneUsageDescription</key><string>Adz Studio records your microphone when you switch on “Record microphone” or record a voice-over.</string>
  <key>NSSpeechRecognitionUsageDescription</key><string>Adz Studio turns what you say in a recording into captions when you click “Make captions”.</string>
</dict>
</plist>
EOF

# Sign with the "Adz Studio Signing" certificate in the login keychain when it exists.
# A fixed certificate keeps the app's identity the same from one build to the next,
# so macOS keeps the screen-recording permission after updates. Without it, fall back
# to a temporary (ad-hoc) signature, which macOS treats as a new app every build.
IDENTITY=$(security find-identity -p codesigning 2>/dev/null | awk '/"Adz Studio Signing"/ {print $2; exit}')
if [ -n "$IDENTITY" ]; then
  codesign --force --sign "$IDENTITY" "$APP"
else
  codesign --force --sign - "$APP"
fi
echo "Built $APP"
