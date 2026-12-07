#!/bin/zsh
# Copyright (C) 2026 Slydog25. SPDX-License-Identifier: GPL-3.0-only
set -euo pipefail

# Build the FocusLock .icns from a freshly rendered 1024x1024 PNG.
# Usage: tools/make_icns.sh   (run from repo root)

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT_DIR"

ICON_DIR="build/icon"
ICONSET_DIR="$ICON_DIR/FocusLock.iconset"
SRC_PNG="$ICON_DIR/icon_1024.png"
OUT_ICNS="src/FocusLock.icns"

mkdir -p "$ICON_DIR"
rm -rf "$ICONSET_DIR"
mkdir -p "$ICONSET_DIR"

echo "==> Rendering icon_1024.png"
swift tools/make_icon.swift "$ICON_DIR"

if [[ ! -f "$SRC_PNG" ]]; then
  echo "error: expected $SRC_PNG to exist" >&2
  exit 1
fi

echo "==> Building iconset"
sips -z 16 16     "$SRC_PNG" --out "$ICONSET_DIR/icon_16x16.png"      >/dev/null
sips -z 32 32     "$SRC_PNG" --out "$ICONSET_DIR/icon_16x16@2x.png"   >/dev/null
sips -z 32 32     "$SRC_PNG" --out "$ICONSET_DIR/icon_32x32.png"      >/dev/null
sips -z 64 64     "$SRC_PNG" --out "$ICONSET_DIR/icon_32x32@2x.png"   >/dev/null
sips -z 128 128   "$SRC_PNG" --out "$ICONSET_DIR/icon_128x128.png"    >/dev/null
sips -z 256 256   "$SRC_PNG" --out "$ICONSET_DIR/icon_128x128@2x.png" >/dev/null
sips -z 256 256   "$SRC_PNG" --out "$ICONSET_DIR/icon_256x256.png"    >/dev/null
sips -z 512 512   "$SRC_PNG" --out "$ICONSET_DIR/icon_256x256@2x.png" >/dev/null
sips -z 512 512   "$SRC_PNG" --out "$ICONSET_DIR/icon_512x512.png"    >/dev/null
cp "$SRC_PNG" "$ICONSET_DIR/icon_512x512@2x.png"

echo "==> Building $OUT_ICNS"
mkdir -p "$(dirname "$OUT_ICNS")"
iconutil -c icns "$ICONSET_DIR" -o "$OUT_ICNS"

echo "==> Done: $OUT_ICNS"
