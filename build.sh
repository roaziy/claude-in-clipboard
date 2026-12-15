#!/bin/sh
# Builds build/ClaudeClip.app (menu bar only, no Dock icon) and runs the self-test.
set -e
cd "$(dirname "$0")"
APP=build/ClaudeClip.app
pkill -x ClaudeClip || true # a running copy whose files get replaced loses its macOS permissions
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS"
cat > "$APP/Contents/Info.plist" <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleIdentifier</key><string>local.claudeclip</string>
  <key>CFBundleName</key><string>ClaudeClip</string>
  <key>CFBundleExecutable</key><string>ClaudeClip</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>1.0</string>
  <key>LSMinimumSystemVersion</key><string>13.0</string>
  <key>LSUIElement</key><true/>
  <key>NSLocationUsageDescription</key><string>macOS shows Wi-Fi network names only to apps with Location access.</string>
  <key>NSLocationWhenInUseUsageDescription</key><string>macOS shows Wi-Fi network names only to apps with Location access.</string>
</dict></plist>
EOF
# Symbols (Wi-Fi icon animation, wifi.swift) is macOS 14+: weak-linked so the app still starts on 13.
swiftc -O -swift-version 5 -target arm64-apple-macos13 -Xlinker -weak_framework -Xlinker Symbols \
  main.swift wifi.swift -o "$APP/Contents/MacOS/ClaudeClip"
"$APP/Contents/MacOS/ClaudeClip" --selftest
# Sign with the certificate named in .sign-identity (gitignored; a SHA-1 from
# `security find-identity -v -p codesigning`), so macOS keeps the Accessibility and
# Documents permissions across rebuilds. No file = ad hoc. Never picks a certificate on its own.
ID=$(tr -d '[:space:]' 2>/dev/null < .sign-identity || true)
codesign --force -s "${ID:--}" "$APP"
echo "Built $APP"
