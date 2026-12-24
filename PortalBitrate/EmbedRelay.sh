#!/bin/bash
set -euo pipefail

app="${TARGET_BUILD_DIR}/${WRAPPER_NAME}"
identity="${CODE_SIGN_IDENTITY:-Developer ID Application: Oliver Ames (84M4ZF255G)}"
relay="${BUILT_PRODUCTS_DIR}/PortalBitrateRelay"

mkdir -p "$app/Contents/MacOS" "$app/Contents/Library/LaunchDaemons"
cp "$relay" "$app/Contents/MacOS/PortalBitrateRelay"
cp "${SRCROOT}/PortalBitrateRelay/com.oliverames.PortalBitrate.relay.plist" \
   "$app/Contents/Library/LaunchDaemons/com.oliverames.PortalBitrate.relay.plist"

if [ "${CODE_SIGNING_ALLOWED:-YES}" = NO ]; then
    exit 0
fi
codesign --force --options runtime --timestamp --sign "$identity" \
    --identifier com.oliverames.PortalBitrate.relay \
    "$app/Contents/MacOS/PortalBitrateRelay"