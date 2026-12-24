#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."

: "${SPARKLE_BIN:?Set SPARKLE_BIN to the bin folder of a Sparkle 2 release}"
: "${NOTES:?Set NOTES to the update description}"
IDENTITY="Developer ID Application: Oliver Ames (84M4ZF255G)"
ACCOUNT="Portal Bitrate Sparkle EdDSA"
REPO="oliverames/portal-bitrate"
feed="docs/appcast.xml"
[ -z "$(git status --porcelain)" ] || { echo "Commit or remove local changes first" >&2; exit 1; }
git fetch -q origin main
[ "$(git rev-parse HEAD)" = "$(git rev-parse origin/main)" ] || { echo "Push main first" >&2; exit 1; }
app="build/Portal Boost.app"
version="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$app/Contents/Info.plist")"
build="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$app/Contents/Info.plist")"
commit="$(/usr/libexec/PlistBuddy -c 'Print :PortalBoostCommit' "$app/Contents/Info.plist" 2>/dev/null || true)"
[ "$commit" = "$(git rev-parse HEAD)" ] || { echo "$app was not built from this commit; run Scripts/build.sh" >&2; exit 1; }
tag="v$version-$build"
dmg="build/PortalBoost-$version.dmg"
spctl --assess --type execute "$app"

rm -rf build/dmg "$dmg" && mkdir build/dmg
ditto "$app" "build/dmg/Portal Boost.app" && ln -s /Applications build/dmg/Applications
hdiutil create -quiet -volname "Portal Boost" -srcfolder build/dmg -ov -format UDZO "$dmg" && rm -rf build/dmg
codesign --sign "$IDENTITY" --timestamp "$dmg"

umask 077
scratch="$(mktemp -d)"
trap 'rm -rf "$scratch"' EXIT
op document get "Ames Consulting App Store Connect AuthKey" --vault Development --output "$scratch/key.p8" </dev/null >/dev/null
key_id="$(op item get "Ames Consulting App Store Connect API Key" --vault Development --fields credential --reveal </dev/null)"
issuer="$(op item get "Ames Consulting App Store Connect Issuer ID" --vault Development --fields credential --reveal </dev/null)"
xcrun notarytool submit "$dmg" --key "$scratch/key.p8" --key-id "$key_id" --issuer "$issuer" --wait
rm -f "$scratch/key.p8"
xcrun stapler staple "$dmg"
spctl --assess --type open --context context:primary-signature "$dmg"

gh release create "$tag" -R "$REPO" --target "$(git rev-parse HEAD)" --title "Portal Boost $version ($build)" --notes "$NOTES" "$dmg"

mkdir "$scratch/archives"
cp "$dmg" "$scratch/archives/"
[ ! -f "$feed" ] || cp "$feed" "$scratch/archives/appcast.xml"
printf '%s\n' "$NOTES" > "$scratch/archives/PortalBoost-$version.txt"
"$SPARKLE_BIN/generate_appcast" --account "$ACCOUNT" --embed-release-notes \
    --download-url-prefix "https://github.com/$REPO/releases/download/$tag/" \
    --link "https://github.com/$REPO" "$scratch/archives"
"$SPARKLE_BIN/sign_update" --account "$ACCOUNT" --verify "$scratch/archives/appcast.xml"
install -m 644 "$scratch/archives/appcast.xml" "$feed"
git add "$feed"
git commit -q -m "Publish Portal Boost $version ($build) to the update feed"
git push -q origin HEAD:main
echo "Released $tag: $dmg"
