#!/bin/bash
# Usage: ./Scripts/build.sh [--adhoc]
set -euo pipefail
cd "$(dirname "$0")/.."

IDENTITY="Developer ID Application: Oliver Ames (84M4ZF255G)"
APP_ID="com.oliverames.PortalBitrate"
RELAY_ID="com.oliverames.PortalBitrate.relay"
VERSION="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' PortalBitrateRelay/Info.plist)"
BUILD="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' PortalBitrateRelay/Info.plist)"
[ "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' PortalBitrate/Info.plist)" = "$BUILD" ] ||
    { echo "The app and relay need the same CFBundleVersion" >&2; exit 1; }
adhoc=false
[ "${1:-}" = --adhoc ] && adhoc=true
# release.sh publishes only an app built from the commit it tags.
committed() { [ -z "$(git status --porcelain)" ] || { echo "Commit or remove local changes first" >&2; exit 1; }; }
if ! $adhoc; then
    committed
    commit="$(git rev-parse HEAD)"
fi

xcodebuild -project PortalBitrate.xcodeproj -scheme PortalBitrate -configuration Release \
    -destination 'platform=macOS' -derivedDataPath build/DerivedData archive \
    -archivePath build/PortalBitrate.xcarchive >/dev/null
relay="$(find build/DerivedData -path '*/BuildProductsPath/Release/PortalBitrateRelay' | head -1)"
[ -n "$relay" ] || { echo "The relay executable was not built" >&2; exit 1; }

app="build/Portal Boost.app"
rm -rf "$app"
ditto -c -k --keepParent "build/PortalBitrate.xcarchive/Products/Applications/Portal Boost.app" build/app.zip
ditto -x -k build/app.zip build/
rm build/app.zip

mkdir -p "$app/Contents/Library/LaunchDaemons"
cp "$relay" "$app/Contents/MacOS/PortalBitrateRelay"
rm -rf "$app/Contents/Resources/PortalBitrateRelay"
cp "PortalBitrateRelay/$RELAY_ID.plist" "$app/Contents/Library/LaunchDaemons/$RELAY_ID.plist"

if $adhoc; then
    codesign --force --sign - --identifier "$RELAY_ID" "$app/Contents/MacOS/PortalBitrateRelay"
    codesign --force --sign - "$app"
    echo "Built $app (ad hoc; the relay will not accept it)"
    exit 0
fi

committed
[ "$(git rev-parse HEAD)" = "$commit" ] || { echo "HEAD moved during the build" >&2; exit 1; }
/usr/libexec/PlistBuddy -c "Add :PortalBoostCommit string $commit" "$app/Contents/Info.plist"

codesign --force --options runtime --timestamp --sign "$IDENTITY" --identifier "$RELAY_ID" \
    "$app/Contents/MacOS/PortalBitrateRelay"
fw="$app/Contents/Frameworks/Sparkle.framework"
for item in "$fw/Versions/B/XPCServices/Installer.xpc" "$fw/Versions/B/XPCServices/Downloader.xpc" \
            "$fw/Versions/B/Autoupdate" "$fw/Versions/B/Updater.app" "$fw"; do
    codesign --force --options runtime --timestamp --preserve-metadata=entitlements --sign "$IDENTITY" "$item"
done
codesign --force --options runtime --timestamp --sign "$IDENTITY" "$app"
codesign --verify --strict --deep --verbose=1 "$app"

umask 077
scratch="$(mktemp -d)"
trap 'rm -rf "$scratch"' EXIT
op document get "Ames Consulting App Store Connect AuthKey" --vault Development --output "$scratch/key.p8" </dev/null >/dev/null
key_id="$(op item get "Ames Consulting App Store Connect API Key" --vault Development --fields credential --reveal </dev/null)"
issuer="$(op item get "Ames Consulting App Store Connect Issuer ID" --vault Development --fields credential --reveal </dev/null)"
ditto -c -k --keepParent "$app" "$scratch/PortalBoost.zip"
xcrun notarytool submit "$scratch/PortalBoost.zip" --key "$scratch/key.p8" --key-id "$key_id" --issuer "$issuer" --wait
rm -f "$scratch/key.p8"
xcrun stapler staple "$app"
spctl --assess --type execute --verbose "$app"
echo "Built, notarized and stapled $app (version $VERSION build $BUILD)"