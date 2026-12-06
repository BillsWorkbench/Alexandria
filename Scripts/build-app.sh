#!/bin/sh
set -eu
cd "$(dirname "$0")/.."
export CLANG_MODULE_CACHE_PATH="${CLANG_MODULE_CACHE_PATH:-$PWD/.build/clang}"
swift build --cache-path "$PWD/.build/cache" "$@" --product LocalRAG
binary_dir="$(swift build --cache-path "$PWD/.build/cache" "$@" --show-bin-path)"
app="$PWD/.build/Alexandria.app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
install -m 644 Resources/Alexandria.icns "$app/Contents/Resources/Alexandria.icns"
install -m 755 "$binary_dir/LocalRAG" "$app/Contents/MacOS/LocalRAG"
cp Scripts/Info.plist "$app/Contents/Info.plist"
xattr -dr com.apple.FinderInfo "$app" 2>/dev/null || true
codesign --force --sign - "$app"
xattr -dr com.apple.FinderInfo "$app" 2>/dev/null || true
codesign --verify --strict "$app"
printf '%s\n' "$app"
