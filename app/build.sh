#!/bin/bash
# Builds "Astera App Midi Bridge.app" into ../build using only the Xcode Command Line Tools.
set -euo pipefail
cd "$(dirname "$0")"
VERSION="${VERSION:-$(cat VERSION)}"
OUT="${OUT:-../build}"
APP="$OUT/Astera App Midi Bridge.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"

# Every error code in the source must be explained in the public list.
for code in $(grep -hoE 'AMB-K2-[0-9]{3}' k2.swift | sort -u); do
  grep -q "$code" ../docs/k2-errors.md || { echo "docs/k2-errors.md is missing $code"; exit 1; }
done

swiftc -parse-as-library -O -swift-version 5 -target arm64-apple-macos13.0 \
  main.swift setup.swift control_sections.swift midi_assignment.swift k2.swift k2_window.swift -o "$APP/Contents/MacOS/AsteraMidiBridge"

cp ../config.json "$APP/Contents/Resources/config.json"

# App icon for the Dock and app switcher.
if [ ! -f AppIcon.icns ]; then
  TMP="$(mktemp -d)"
  swiftc -O make_icon.swift -o "$TMP/make_icon"
  "$TMP/make_icon" "$TMP/AppIcon.iconset"
  iconutil -c icns "$TMP/AppIcon.iconset" -o AppIcon.icns
  rm -rf "$TMP"
fi
cp AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"

cat > "$APP/Contents/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleName</key><string>Astera App Midi Bridge</string>
  <key>CFBundleDisplayName</key><string>Astera App Midi Bridge</string>
  <key>CFBundleIdentifier</key><string>com.jonpike.asteramidibridge</string>
  <key>CFBundleExecutable</key><string>AsteraMidiBridge</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>$VERSION</string>
  <key>CFBundleVersion</key><string>1</string>
  <key>LSMinimumSystemVersion</key><string>13.0</string>
  <key>NSHighResolutionCapable</key><true/>
  <key>NSAppTransportSecurity</key>
  <dict><key>NSAllowsArbitraryLoads</key><true/></dict>
  <key>NSLocalNetworkUsageDescription</key><string>Sends commands to AsteraApp's Remote Control server.</string>
  <key>UTExportedTypeDeclarations</key>
  <array>
    <dict>
      <key>UTTypeIdentifier</key><string>com.jonpike.asteramidibridge.control-section</string>
      <key>UTTypeDescription</key><string>Astera App Midi Bridge Control Section</string>
      <key>UTTypeConformsTo</key><array><string>public.data</string></array>
    </dict>
  </array>
</dict>
</plist>
EOF

codesign --force --sign - "$APP" >/dev/null 2>&1 || true
echo "Built: $APP (version $VERSION)"
