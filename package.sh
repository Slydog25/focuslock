#!/bin/zsh
# Copyright (C) 2026 Slydog25. SPDX-License-Identifier: GPL-3.0-only
# Build FocusLock and package it as dist/FocusLock.dmg (app + Applications shortcut)
set -euo pipefail
cd "${0:A:h}"
./build.sh
STAGE=build/dmg; rm -rf $STAGE; mkdir -p $STAGE dist
cp -R build/FocusLock.app $STAGE/
ln -s /Applications $STAGE/Applications
cp LICENSE $STAGE/LICENSE.txt
rm -f dist/FocusLock.dmg
hdiutil create -quiet -volname FocusLock -srcfolder $STAGE -ov -format UDZO dist/FocusLock.dmg
# The staged copy would show up in Spotlight as a second FocusLock: forget it and delete it
/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -u "$PWD/$STAGE/FocusLock.app" 2>/dev/null || true
rm -rf $STAGE
echo "dist/FocusLock.dmg ($(du -h dist/FocusLock.dmg | cut -f1))"
