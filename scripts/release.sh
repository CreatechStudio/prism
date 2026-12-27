#!/bin/zsh
# Builds Unsung and packages it as a DMG and a zip in dist/, with the zip signed for Sparkle. No Apple Developer
# account needed; scripts/publish.sh ships it.
#
# Uses two things from the login Keychain. Back both up: without them, installed copies can't be updated smoothly.
#   - "Prism Self-Signed", a code signing certificate. macOS ties the audio and Automation permissions to it, so
#     they survive an update (an ad-hoc signature is new every time, and macOS would ask again).
#   - The EdDSA key Sparkle's generate_keys made (--account prism). Its public half is SUPublicEDKey in Info.plist.
# The app isn't notarized: the first time, people open it from System Settings › Privacy & Security › Open Anyway.
set -euo pipefail
cd "$(dirname "$0")/../Prism"

VERSION=$(awk -F'"' '/MARKETING_VERSION/{print $2; exit}' project.yml)
BUILD=../build/release
DIST=../dist
IDENTITY="Prism Self-Signed"
rm -rf "$BUILD" && mkdir -p "$BUILD" "$DIST"

echo "▸ Generating project"
xcodegen generate >/dev/null

echo "▸ Building Unsung $VERSION"
xcodebuild -project Prism.xcodeproj -scheme Prism -configuration Release \
  -derivedDataPath ../.build/Release build -quiet
APP="$BUILD/Unsung.app"
ditto ../.build/Release/Build/Products/Release/Unsung.app "$APP"

echo "▸ Signing"
# Inside out, as Sparkle's documentation asks (never --deep).
SPARKLE="$APP/Contents/Frameworks/Sparkle.framework"
sign() { codesign --force --sign "$IDENTITY" --options runtime --timestamp=none "$@" }
sign "$SPARKLE/Versions/B/XPCServices/Installer.xpc"
sign --preserve-metadata=entitlements "$SPARKLE/Versions/B/XPCServices/Downloader.xpc"
sign "$SPARKLE/Versions/B/Autoupdate"
sign "$SPARKLE/Versions/B/Updater.app"
sign "$SPARKLE"
sign "$APP/Contents/Frameworks/libNowPlayingHelper.dylib"
sign --entitlements Resources/Prism.entitlements "$APP"
codesign --verify --deep --strict "$APP"

echo "▸ Packaging"
rm -f "$DIST/Unsung-$VERSION.zip" "$DIST/Unsung-$VERSION.dmg"
# Named Prism.app inside: copies up to 1.1.9 have another bundle ID, so the name is all their updater knows it by.
STAGE=$(mktemp -d)
ditto "$APP" "$STAGE/Prism.app"
ditto -c -k --sequesterRsrc --keepParent "$STAGE/Prism.app" "$DIST/Unsung-$VERSION.zip"
rm -rf "$STAGE/Prism.app"
cp -R "$APP" "$STAGE/" && ln -s /Applications "$STAGE/Applications"
# hdiutil now and then fails for no lasting reason ("Resource busy"), so it gets a few tries.
for try in 1 2 3; do
  hdiutil create -volname "Unsung" -srcfolder "$STAGE" -ov -format UDZO -fs APFS "$DIST/Unsung-$VERSION.dmg" >/dev/null && break
  [[ $try == 3 ]] && { echo "Couldn't make the DMG." >&2; exit 1; }
  sleep 3
done
rm -rf "$STAGE"
"../.build/Release/SourcePackages/artifacts/sparkle/Sparkle/bin/sign_update" --account prism "$DIST/Unsung-$VERSION.zip" > "$DIST/Unsung-$VERSION.sig"
echo "✓ dist/Unsung-$VERSION.dmg and .zip (self-signed, not notarized; zip signed for updates)"

echo "▸ Installing to /Applications"
# Asked to quit, Unsung puts Music's volume back; killed, it can't. The second ID is the one it had up to 1.1.9.
# It was called Prism up to 1.1.10, and two copies with one ID confuse macOS, so that one goes too.
osascript -e 'quit app id "com.createchstudio.prism"' >/dev/null 2>&1 || true
osascript -e 'quit app id "com.mattfalconer.Prism"' >/dev/null 2>&1 || true
pkill -x Unsung 2>/dev/null || true
pkill -x Prism 2>/dev/null || true
rm -rf /Applications/Unsung.app /Applications/Prism.app
ditto "$APP" /Applications/Unsung.app
echo "✓ Installed /Applications/Unsung.app ($VERSION)"
