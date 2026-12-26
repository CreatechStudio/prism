#!/bin/zsh
# Builds Prism and packages it as a DMG and a zip in dist/, with the zip signed for Sparkle. No Apple Developer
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

echo "▸ Building Prism $VERSION"
xcodebuild -project Prism.xcodeproj -scheme Prism -configuration Release \
  -derivedDataPath ../.build/Release build -quiet
APP="$BUILD/Prism.app"
ditto ../.build/Release/Build/Products/Release/Prism.app "$APP"

echo "▸ Signing"
# Inside out, as Sparkle's documentation asks (never --deep).
SPARKLE="$APP/Contents/Frameworks/Sparkle.framework"
sign() { codesign --force --sign "$IDENTITY" --options runtime --timestamp=none "$@" }
sign "$SPARKLE/Versions/B/XPCServices/Installer.xpc"
sign --preserve-metadata=entitlements "$SPARKLE/Versions/B/XPCServices/Downloader.xpc"
sign "$SPARKLE/Versions/B/Autoupdate"
sign "$SPARKLE/Versions/B/Updater.app"
sign "$SPARKLE"
sign --entitlements Resources/Prism.entitlements "$APP"
codesign --verify --deep --strict "$APP"

echo "▸ Packaging"
rm -f "$DIST/Prism-$VERSION.zip" "$DIST/Prism-$VERSION.dmg"
ditto -c -k --sequesterRsrc --keepParent "$APP" "$DIST/Prism-$VERSION.zip"
STAGE=$(mktemp -d)
cp -R "$APP" "$STAGE/" && ln -s /Applications "$STAGE/Applications"
# hdiutil now and then fails for no lasting reason ("Resource busy"), so it gets a few tries.
for try in 1 2 3; do
  hdiutil create -volname "Prism" -srcfolder "$STAGE" -ov -format UDZO -fs APFS "$DIST/Prism-$VERSION.dmg" >/dev/null && break
  [[ $try == 3 ]] && { echo "Couldn't make the DMG." >&2; exit 1; }
  sleep 3
done
rm -rf "$STAGE"
"../.build/Release/SourcePackages/artifacts/sparkle/Sparkle/bin/sign_update" --account prism "$DIST/Prism-$VERSION.zip" > "$DIST/Prism-$VERSION.sig"
echo "✓ dist/Prism-$VERSION.dmg and .zip (self-signed, not notarized; zip signed for updates)"

echo "▸ Installing to /Applications"
# Asked to quit, Prism puts Music's volume back; killed, it can't. The second ID is the one it had up to 1.1.9.
osascript -e 'quit app id "com.createchstudio.prism"' >/dev/null 2>&1 || true
osascript -e 'quit app id "com.mattfalconer.Prism"' >/dev/null 2>&1 || true
pkill -x Prism 2>/dev/null || true
rm -rf /Applications/Prism.app
ditto "$APP" /Applications/Prism.app
echo "✓ Installed /Applications/Prism.app ($VERSION)"
