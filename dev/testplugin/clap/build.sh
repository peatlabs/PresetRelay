#!/usr/bin/env zsh
# SPDX-License-Identifier: Apache-2.0
# Builds PRTestCLAP.clap (a macOS bundle) into <repo>/build/testplugin/PRTestCLAP.clap.
#   CLAP_INCLUDE=<dir>  folder that contains clap/clap.h (github.com/free-audio/clap, include/);
#                       the usual install locations are searched if unset
set -euo pipefail

if (( $# > 0 )); then
  print -u2 "usage: ${0:t} (no arguments; set CLAP_INCLUDE in the environment)"
  exit 2
fi

here=${0:A:h}
root=${here:h:h:h}
bundle="$root/build/testplugin/PRTestCLAP.clap"

clap=""
for c in "${CLAP_INCLUDE:-}" /usr/local/include /opt/homebrew/include "$HOME/clap/include" "$root/../clap/include"; do
  if [[ -n $c && -f $c/clap/clap.h ]]; then clap=$c; break; fi
done
if [[ -z $clap ]]; then
  print -u2 "error: CLAP headers not found; set CLAP_INCLUDE to the folder containing clap/clap.h"
  exit 1
fi

rm -rf "$bundle"
mkdir -p "$bundle/Contents/MacOS"
clang++ -std=c++17 -O1 -bundle -fvisibility=hidden -I"$clap" -I"$root/plugin/sdk/cpp" -I"$root/plugin/sdk/clap" \
  "$here/PRTestCLAP.cpp" -o "$bundle/Contents/MacOS/PRTestCLAP"
cat > "$bundle/Contents/Info.plist" <<'PL'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleExecutable</key><string>PRTestCLAP</string>
<key>CFBundleIdentifier</key><string>com.presetrelay.prtestclap</string>
<key>CFBundlePackageType</key><string>BNDL</string>
<key>CFBundleName</key><string>PRTestCLAP</string>
<key>CFBundleVersion</key><string>1.0</string>
</dict></plist>
PL
codesign --force -s - "$bundle"
print "built $bundle"
