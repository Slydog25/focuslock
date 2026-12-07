#!/bin/zsh
# Copyright (C) 2026 Slydog25. SPDX-License-Identifier: GPL-3.0-only
# Compile FocusLock.app into build/. Usage: ./build.sh [--install]
set -euo pipefail
cd "${0:A:h}"
APP=build/FocusLock.app
rm -rf "$APP"; mkdir -p "$APP/Contents/MacOS"
cp src/Info.plist "$APP/Contents/Info.plist"
mkdir -p "$APP/Contents/Resources"; [[ -f src/FocusLock.icns ]] && cp src/FocusLock.icns "$APP/Contents/Resources/"
# Universal binary (Apple Silicon + Intel), runs on macOS 14 Sonoma and later
OBJ=build/obj; mkdir -p $OBJ
for arch in arm64 x86_64; do
  swiftc -O -swift-version 5 -parse-as-library -target $arch-apple-macos14 \
    src/Core.swift src/FocusLock.swift src/Launcher.swift src/Tutorial.swift src/LockIn.swift \
    -o "$OBJ/FocusLock-$arch" -framework Cocoa -framework CryptoKit
done
lipo -create "$OBJ/FocusLock-arm64" "$OBJ/FocusLock-x86_64" -output "$APP/Contents/MacOS/FocusLock"
# The launcher starts locks through the bundled CLI
install -m 755 src/focuslock "$APP/Contents/Resources/focuslock"
install -m 644 LICENSE "$APP/Contents/Resources/LICENSE"
# Ad-hoc signing by default. Set FOCUSLOCK_SIGN_IDENTITY (and FOCUSLOCK_KEYCHAIN if the identity
# lives in its own keychain) to sign with a fixed certificate, so macOS keeps the Accessibility
# permission across rebuilds instead of resetting it every time.
if [[ -n "${FOCUSLOCK_SIGN_IDENTITY:-}" ]]; then
  kc=(); [[ -n "${FOCUSLOCK_KEYCHAIN:-}" ]] && kc=(--keychain "$FOCUSLOCK_KEYCHAIN")
  codesign --force --sign "$FOCUSLOCK_SIGN_IDENTITY" "${kc[@]}" "$APP"
else
  codesign --force --sign - "$APP" >/dev/null 2>&1
fi
zsh -n src/focuslock
if [[ "${1:-}" == --install ]]; then
  mkdir -p ~/Applications ~/.local/bin
  # Move rather than copy, so Spotlight and Launchpad only ever see one FocusLock
  rm -rf ~/Applications/FocusLock.app && mv "$APP" ~/Applications/
  install -m 755 src/focuslock ~/.local/bin/focuslock
  echo "Installed ~/Applications/FocusLock.app and ~/.local/bin/focuslock"
fi
echo BUILD OK
