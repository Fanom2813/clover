#!/bin/sh
# Makes Clover.app (macOS) from a size-optimised build, signed ad hoc.
#   sh tools/bundle.sh
set -e
cd "$(dirname "$0")/.."
zig build -Doptimize=small --prefix zig-out/release
APP=zig-out/Clover.app
# No web view may creep back in through a dependency.
if otool -L zig-out/release/bin/clover | grep -q WebKit; then echo "WebKit is linked" >&2; exit 1; fi
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp zig-out/release/bin/clover "$APP/Contents/MacOS/clover"
cp assets/fonts/OFL.txt THIRD_PARTY_NOTICES.md "$APP/Contents/Resources/"
cat > "$APP/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleName</key><string>Clover</string>
  <key>CFBundleDisplayName</key><string>Clover</string>
  <key>CFBundleIdentifier</key><string>dev.clover.app</string>
  <key>CFBundleExecutable</key><string>clover</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>0.1.0</string>
  <key>CFBundleVersion</key><string>1</string>
  <key>LSMinimumSystemVersion</key><string>13.0</string>
  <key>NSHighResolutionCapable</key><true/>
  <key>NSSpeechRecognitionUsageDescription</key><string>Clover uses speech recognition only when you press the microphone button with the system's recogniser chosen.</string>
  <key>NSMicrophoneUsageDescription</key><string>Clover records only while you press the microphone button, to turn your speech into text on this computer.</string>
  <key>NSSupportsAutomaticGraphicsSwitching</key><true/>
</dict></plist>
PLIST
codesign --force --sign - "$APP"
du -sh "$APP"
