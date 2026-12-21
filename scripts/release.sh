#!/bin/bash
# Builds a signed Release DMG in dist/. Notarizes and staples it when a
# notarytool keychain profile named "earshot" exists; create one with:
#   xcrun notarytool store-credentials earshot --apple-id <id> --team-id <your team id>
# Installed copies update themselves from dist/appcast.xml, signed with the
# private key in the "earshot" account of Sparkle's Keychain item. Upload
# everything in dist/ to the GitHub release.
set -euo pipefail
cd "$(dirname "$0")/.."
profile="${NOTARY_PROFILE:-earshot}"

xcodegen generate -q
xcodebuild -project Earshot.xcodeproj -scheme Earshot -configuration Release \
  -derivedDataPath build/release build -quiet
app="build/release/Build/Products/Release/Earshot.app"

# Xcode signs Sparkle's framework but not the helpers inside it, and
# notarization needs every one signed. Inside out, so outer seals stay valid.
sparkle="$app/Contents/Frameworks/Sparkle.framework"
sign() { codesign --force --options runtime --timestamp --sign "Developer ID Application" "$@"; }
sign "$sparkle/Versions/B/XPCServices/Installer.xpc"
sign --preserve-metadata=entitlements "$sparkle/Versions/B/XPCServices/Downloader.xpc"
sign "$sparkle/Versions/B/Autoupdate"
sign "$sparkle/Versions/B/Updater.app"
sign "$sparkle"
sign --entitlements Earshot/Earshot.entitlements "$app"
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
signature=$(build/release/SourcePackages/artifacts/sparkle/Sparkle/bin/sign_update --account earshot "$dmg")
build=$(/usr/libexec/PlistBuddy -c "Print CFBundleVersion" "$app/Contents/Info.plist")
minimum=$(/usr/libexec/PlistBuddy -c "Print LSMinimumSystemVersion" "$app/Contents/Info.plist")
repo="https://github.com/halfwoods/earshot"
cat > dist/appcast.xml <<EOF
<?xml version="1.0" encoding="utf-8"?>
<rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle">
  <channel>
    <title>Earshot</title>
    <item>
      <title>$version</title>
      <pubDate>$(LC_ALL=C date -u "+%a, %d %b %Y %H:%M:%S +0000")</pubDate>
      <sparkle:version>$build</sparkle:version>
      <sparkle:shortVersionString>$version</sparkle:shortVersionString>
      <sparkle:minimumSystemVersion>$minimum</sparkle:minimumSystemVersion>
      <sparkle:fullReleaseNotesLink>$repo/releases/tag/v$version</sparkle:fullReleaseNotesLink>
      <enclosure url="$repo/releases/download/v$version/Earshot-$version.dmg" type="application/octet-stream" $signature />
    </item>
  </channel>
</rss>
EOF
xmllint --noout dist/appcast.xml
# A copy under a fixed name lets download links point at the latest release.
cp "$dmg" dist/Earshot.dmg
echo "$dmg"
