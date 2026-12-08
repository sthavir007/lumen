#!/bin/zsh
# Builds Lumen into ~/Applications/Lumen.app (menu bar app, signed with the Apple Development cert).
set -e
cd "$(dirname "$0")"
APP=~/Applications/Lumen.app
pkill -x Lumen 2>/dev/null || true
rm -rf "$APP"; mkdir -p "$APP/Contents/MacOS"
swiftc -O -target arm64-apple-macos14.0 Lumen.swift -o "$APP/Contents/MacOS/Lumen"
cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleIdentifier</key><string>com.sthavir.lumen</string>
  <key>CFBundleName</key><string>Lumen</string>
  <key>CFBundleExecutable</key><string>Lumen</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>1.0</string>
  <key>CFBundleVersion</key><string>1</string>
  <key>NSAppSleepDisabled</key><true/>
  <key>LSUIElement</key><true/>
</dict></plist>
PLIST
SIGN_ID=$(security find-identity -v -p codesigning | grep -m1 "Apple Development" | awk '{print $2}')
codesign --force -s "${SIGN_ID:--}" "$APP"
echo "built $APP"
