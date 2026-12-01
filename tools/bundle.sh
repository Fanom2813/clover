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
# The same Info.plist is in the executable itself (`main.zig`).
cp src/platform/Info.plist "$APP/Contents/Info.plist"
codesign --force --sign - "$APP"
du -sh "$APP"
