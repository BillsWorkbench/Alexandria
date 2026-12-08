#!/bin/zsh
set -eu
cd "${0:A:h}"
stage=$(mktemp -d /tmp/handyocr-build.XXXXXXXX)
trap 'rm -rf -- "$stage"' EXIT
app="$stage/HandyOCR.app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources" .build
swiftc -O -swift-version 6 -target "$(uname -m)-apple-macos26.0" \
  -module-cache-path "$PWD/.build" -parse-as-library Sources/*.swift ../Handoff/*.swift -o "$app/Contents/MacOS/HandyOCR"
cp Resources/Info.plist "$app/Contents/Info.plist"
cp Resources/AppIcon.icns "$app/Contents/Resources/"
codesign --force --sign - "$app"
ditto "$app" HandyOCR.app
ditto -c -k --norsrc --keepParent "$app" HandyOCR-macOS.zip
