#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
root="$PWD"
out="$root/dist"
mkdir -p "$out"
stage=$(mktemp -d "$out/.build-XXXXXX")
trap 'rm -rf "$stage"' EXIT

# Some standalone Command Line Tools kits ship a macOS 27 SDK without the
# corresponding SwiftUI macro plugin. Use the installed 26.x SDK in this case.
sdk=$(/usr/bin/xcrun --sdk macosx --show-sdk-path)
fallback=/Library/Developer/CommandLineTools/SDKs/MacOSX26.5.sdk
if [[ -d "$fallback" && "$sdk" == /Library/Developer/CommandLineTools/* ]]; then sdk="$fallback"; fi
swift build --sdk "$sdk" -c release --product RySSH
products=$(swift build --sdk "$sdk" -c release --show-bin-path)
app="$stage/RySSH.app"
resources="$app/Contents/Resources"
runtime="$resources/runtime"
mkdir -p "$app/Contents/MacOS" "$runtime" "$stage/AppIcon.iconset" "$resources/Licenses"
cp "$products/RySSH" "$app/Contents/MacOS/RySSH"
for bundle in "$products"/*.bundle; do
  if [[ -d "$bundle" ]]; then ditto "$bundle" "$resources/$(basename "$bundle")"; fi
done
swift -sdk "$sdk" scripts/make-icon.swift "$stage/AppIcon.iconset"
iconutil -c icns -o "$resources/AppIcon.icns" "$stage/AppIcon.iconset"
cp -R src bin package.json "$runtime/"
ditto node_modules "$runtime/node_modules"
node_bin=$(node -p 'process.execPath')
arch=$(uname -m)
if [[ "$(lipo -archs "$node_bin")" == *" "* ]]; then
  lipo "$node_bin" -thin "$arch" -output "$runtime/node"
else
  cp "$node_bin" "$runtime/node"
fi
chmod +x "$runtime/node" "$runtime/bin/ryssh.js" "$runtime/bin/local-password-askpass.sh" "$runtime/bin/desktop-askpass.sh"
node --input-type=module - "$runtime/ryssh-source.json" <<'JS'
import { writeFileSync } from 'node:fs';
import { resolve } from 'node:path';
writeFileSync(process.argv[2], JSON.stringify({ node: process.execPath, cli: resolve('bin/ryssh.js') }));
JS
cp .build/checkouts/SwiftTerm/LICENSE "$resources/Licenses/SwiftTerm.txt"
node_version=$(node --version)
node_license=".build/node-license-$node_version.txt"
if [[ ! -s "$node_license" ]]; then
  curl -fsSL --retry 2 "https://raw.githubusercontent.com/nodejs/node/$node_version/LICENSE" -o "$stage/node-license.txt"
  mv "$stage/node-license.txt" "$node_license"
fi
cp "$node_license" "$resources/Licenses/Node.txt"
cat > "$app/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleExecutable</key><string>RySSH</string>
<key>CFBundleName</key><string>RySSH</string>
<key>CFBundleDisplayName</key><string>RySSH</string>
<key>CFBundleIdentifier</key><string>local.ryssh.desktop</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleShortVersionString</key><string>0.14.0</string>
<key>CFBundleVersion</key><string>23</string>
<key>CFBundleDevelopmentRegion</key><string>zh_CN</string>
<key>CFBundleIconFile</key><string>AppIcon</string>
<key>LSMinimumSystemVersion</key><string>14.0</string>
<key>NSAppTransportSecurity</key><dict>
  <key>NSExceptionDomains</key><dict>
    <key>localhost</key><dict><key>NSExceptionAllowsInsecureHTTPLoads</key><true/></dict>
    <key>127.0.0.0/8</key><dict><key>NSExceptionAllowsInsecureHTTPLoads</key><true/></dict>
    <key>::1</key><dict><key>NSExceptionAllowsInsecureHTTPLoads</key><true/></dict>
  </dict>
</dict>
<key>NSHighResolutionCapable</key><true/>
</dict></plist>
PLIST
codesign --force --sign - "$runtime/node"
codesign --force --sign - "$app"
codesign --verify --strict "$app"
if [[ -e "$out/RySSH.app" ]]; then
  if [[ "$(/usr/libexec/PlistBuddy -c 'Print CFBundleIdentifier' "$out/RySSH.app/Contents/Info.plist")" != local.ryssh.desktop ]]; then
    echo '目标位置已被其他应用使用。' >&2; exit 1
  fi
  mv "$out/RySSH.app" "$stage/previous.app"
fi
if ! mv "$app" "$out/RySSH.app"; then
  if [[ -e "$stage/previous.app" ]]; then mv "$stage/previous.app" "$out/RySSH.app"; fi
  exit 1
fi
echo "$out/RySSH.app"
