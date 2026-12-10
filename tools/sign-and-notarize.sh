#!/bin/bash
# SPDX-License-Identifier: GPL-3.0-or-later
# Copyright (C) 2026 Jed B and Lucid contributors
#
# Signs build/Lucid.app with a Developer ID, notarizes and staples it, and writes Lucid.zip.
# Run on the Mac that holds the Developer ID Application certificate (after ./build.sh):
#
#   SIGN_ID="Developer ID Application: Name (TEAMID)" NOTARY_PROFILE=lucid tools/sign-and-notarize.sh
#
# One-time notary login (stored in that Mac's Keychain, never in this repo):
#   xcrun notarytool store-credentials lucid --apple-id <apple id> --team-id <TEAMID> --password <app-specific password>
# DRY_RUN=1 signs ad hoc and skips notarization (checks the script without a certificate).
set -euo pipefail
cd "$(dirname "$0")/.."
APP="build/Lucid.app"
APPEX="$APP/Contents/Extensions/LucidWallpaper.appex"
[ -d "$APP" ] || { echo "Run ./build.sh first"; exit 1; }
if [ -n "${DRY_RUN:-}" ]; then ID="-"; else ID="${SIGN_ID:?set SIGN_ID to the Developer ID Application identity}"; : "${NOTARY_PROFILE:?set NOTARY_PROFILE (xcrun notarytool store-credentials)}"; fi
OPTS=(--force --timestamp --options runtime --sign "$ID")
[ "$ID" = "-" ] && OPTS=(--force --options runtime --sign -)
# Inside out, never --deep: --deep would re-sign the extension without its sandbox entitlements.
if [ -d "$APPEX" ]; then
  codesign "${OPTS[@]}" --entitlements build/LucidWallpaper.entitlements "$APPEX"
fi
codesign "${OPTS[@]}" "$APP"
codesign --verify --strict --deep --verbose=2 "$APP"
rm -f Lucid.zip
if [ -n "${DRY_RUN:-}" ]; then
  ditto -c -k --sequesterRsrc --keepParent "$APP" Lucid.zip
  echo "Dry run: signed ad hoc with hardened runtime, not notarized. Lucid.zip written."; exit 0
fi
ditto -c -k --sequesterRsrc --keepParent "$APP" build/notarize.zip
xcrun notarytool submit build/notarize.zip --keychain-profile "$NOTARY_PROFILE" --wait
xcrun stapler staple "$APP"
xcrun stapler validate "$APP"
spctl --assess --type execute --verbose=2 "$APP"
ditto -c -k --sequesterRsrc --keepParent "$APP" Lucid.zip
shasum -a 256 Lucid.zip | tee Lucid.zip.sha256
echo "Signed, notarized and stapled: Lucid.zip"
