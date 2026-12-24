#!/usr/bin/env zsh
# SPDX-License-Identifier: Apache-2.0
# Builds the Audio Unit v2 test plugin (PRTestAU.c, aumu/PCt1/PCnx, no preset) into <repo>/build/testplugin/PRTestAU.component,
# ad-hoc signed. Install it with dev/test-plugins.sh install.
set -euo pipefail

if (( $# > 0 )); then
  print -u2 "usage: ${0:t} (no arguments)"
  exit 2
fi

here=${0:A:h}
root=${here:h:h}
bundle="$root/build/testplugin/PRTestAU.component"

rm -rf "$bundle"
mkdir -p "$bundle/Contents/MacOS"
clang -O1 -bundle "$here/PRTestAU.c" \
  -framework AudioToolbox -framework CoreFoundation -o "$bundle/Contents/MacOS/PRTestAU"
cp "$here/Info.plist" "$bundle/Contents/Info.plist"
codesign --force -s - "$bundle"
print "built $bundle"
