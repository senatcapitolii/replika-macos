#!/bin/zsh
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
build_dir="$(mktemp -d "${TMPDIR:-/tmp}/replika-build.XXXXXX")"
trap 'rm -rf "$build_dir"' EXIT

app_name="Replika.app"
staging="$build_dir/$app_name"
mkdir -p "$staging/Contents/MacOS" "$staging/Contents/Resources" "$root/dist"

arch="$(uname -m)"
swiftc -O -swift-version 6 -target "$arch-apple-macosx14.0" \
    -module-cache-path "$build_dir/module-cache" \
    -module-name Replika \
    "$root"/Sources/Replika/*.swift -o "$staging/Contents/MacOS/Replika"

cp "$root/Scripts/Info.plist" "$staging/Contents/Info.plist"
cp -R "$root/Resources/Languages" "$staging/Contents/Resources/"
"$staging/Contents/MacOS/Replika" --verify-localizations "$staging/Contents/Resources/Languages"
"$staging/Contents/MacOS/Replika" --make-app-icon "$staging/Contents/Resources/Replika.icns"
codesign --force --sign - --entitlements "$root/Scripts/Entitlements.plist" "$staging"

rm -rf "$root/dist/$app_name"
mv "$staging" "$root/dist/$app_name"
printf '%s\n' "$root/dist/$app_name"
