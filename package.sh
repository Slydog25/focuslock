#!/bin/zsh
# Copyright (C) 2026 Slydog25. SPDX-License-Identifier: GPL-3.0-only
# Build FocusLock and package it as dist/FocusLock.dmg (app + Applications shortcut).
#
# Unsigned (ad-hoc) by default. For a release that opens without Gatekeeper warnings:
#   FOCUSLOCK_SIGN_IDENTITY  "Developer ID Application: Name (TEAMID)" signs the app and the DMG
#   FOCUSLOCK_KEYCHAIN       optional keychain that holds the identity
# and, to notarize and staple, either
#   FOCUSLOCK_NOTARY_PROFILE a profile saved with `xcrun notarytool store-credentials`
# or
#   APPLE_ID, APPLE_TEAM_ID, APPLE_APP_PASSWORD (an app-specific password from appleid.apple.com)
set -euo pipefail
cd "${0:A:h}"
./build.sh
STAGE=build/dmg; rm -rf $STAGE; mkdir -p $STAGE dist
cp -R build/FocusLock.app $STAGE/
ln -s /Applications $STAGE/Applications
cp LICENSE $STAGE/LICENSE.txt
DMG=dist/FocusLock.dmg
rm -f $DMG
hdiutil create -quiet -volname FocusLock -srcfolder $STAGE -ov -format UDZO $DMG
# The staged copy would show up in Spotlight as a second FocusLock: forget it and delete it
/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -u "$PWD/$STAGE/FocusLock.app" 2>/dev/null || true
rm -rf $STAGE

if [[ -n "${FOCUSLOCK_SIGN_IDENTITY:-}" ]]; then
  kc=(); [[ -n "${FOCUSLOCK_KEYCHAIN:-}" ]] && kc=(--keychain "$FOCUSLOCK_KEYCHAIN")
  codesign --force --timestamp --sign "$FOCUSLOCK_SIGN_IDENTITY" "${kc[@]}" $DMG
  auth=()
  if [[ -n "${FOCUSLOCK_NOTARY_PROFILE:-}" ]]; then
    auth=(--keychain-profile "$FOCUSLOCK_NOTARY_PROFILE")
  elif [[ -n "${APPLE_ID:-}" && -n "${APPLE_TEAM_ID:-}" && -n "${APPLE_APP_PASSWORD:-}" ]]; then
    auth=(--apple-id "$APPLE_ID" --team-id "$APPLE_TEAM_ID" --password "$APPLE_APP_PASSWORD")
  fi
  if (( ${#auth} )); then
    echo "Notarizing (usually a few minutes)..."
    out=$(xcrun notarytool submit $DMG "${auth[@]}" --wait --output-format json) || true
    echo "$out"
    status=$(print -r -- "$out" | plutil -extract status raw -o - - 2>/dev/null || true)
    if [[ "$status" != Accepted ]]; then
      id=$(print -r -- "$out" | plutil -extract id raw -o - - 2>/dev/null || true)
      [[ -n "$id" ]] && xcrun notarytool log "$id" "${auth[@]}" || true
      echo "Notarization failed" >&2; exit 1
    fi
    xcrun stapler staple $DMG
    xcrun stapler validate $DMG
    spctl --assess --type open --context context:primary-signature -v $DMG
  else
    echo "Signed but not notarized: set FOCUSLOCK_NOTARY_PROFILE or APPLE_ID/APPLE_TEAM_ID/APPLE_APP_PASSWORD"
  fi
fi
echo "$DMG ($(du -h $DMG | cut -f1))"
