#!/bin/bash
# Builds a signed Release DMG in dist/. Notarizes and staples it when a
# notarytool keychain profile named "earshot" exists; create one with:
#   xcrun notarytool store-credentials earshot --apple-id <id> --team-id <your team id>
set -euo pipefail
cd "$(dirname "$0")/.."
profile="${NOTARY_PROFILE:-earshot}"

xcodegen generate -q
xcodebuild -project Earshot.xcodeproj -scheme Earshot -configuration Release \
  -derivedDataPath build/release build -quiet
app="build/release/Build/Products/Release/Earshot.app"
codesign --verify --deep --strict "$app"
version=$(/usr/libexec/PlistBuddy -c "Print CFBundleShortVersionString" "$app/Contents/Info.plist")

rm -rf dist && mkdir -p dist/stage
cp -R "$app" dist/stage/
ln -s /Applications dist/stage/Applications
dmg="dist/Earshot-$version.dmg"
hdiutil create -quiet -volname "Earshot" -srcfolder dist/stage -ov -format UDZO "$dmg"
rm -rf dist/stage
codesign --sign "Developer ID Application" --timestamp "$dmg"

if xcrun notarytool history --keychain-profile "$profile" >/dev/null 2>&1; then
  xcrun notarytool submit "$dmg" --keychain-profile "$profile" --wait
  xcrun stapler staple "$dmg"
  spctl -a -t open --context context:primary-signature -v "$dmg"
else
  echo "warning: no notarytool profile \"$profile\"; $dmg is signed but not notarized" >&2
fi
# A copy under a fixed name lets download links point at the latest release.
cp "$dmg" dist/Earshot.dmg
echo "$dmg"
