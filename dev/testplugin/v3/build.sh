#!/usr/bin/env zsh
# SPDX-License-Identifier: Apache-2.0
# Builds PRTestAUv3.app (container app plus Audio Unit v3 extension), ad-hoc signed, into
# <repo>/build/testplugin/PRTestAUv3.app. Install it with dev/test-plugins.sh install.
set -euo pipefail

if (( $# > 0 )); then
  print -u2 "usage: ${0:t} (no arguments)"
  exit 2
fi

here=${0:A:h}
root=${here:h:h:h}
app="$root/build/testplugin/PRTestAUv3.app"
ext="$app/Contents/PlugIns/PRTestAUv3Ext.appex"

rm -rf "$app"
mkdir -p "$app/Contents/MacOS" "$ext/Contents/MacOS"
swiftc -O -parse-as-library -application-extension -module-name PRTestAUv3Ext \
  "$here/Ext.swift" "$root/plugin/sdk/swift/PresetRelay.swift" \
  -o "$ext/Contents/MacOS/PRTestAUv3Ext" \
  -Xlinker -e -Xlinker _NSExtensionMain -framework AVFoundation -framework AudioToolbox -framework CoreAudioKit
cp "$here/ExtInfo.plist" "$ext/Contents/Info.plist"
swiftc -O "$here/App.swift" -o "$app/Contents/MacOS/PRTestAUv3" -framework AppKit
cp "$here/AppInfo.plist" "$app/Contents/Info.plist"
codesign --force -s - --entitlements "$here/ext.entitlements" "$ext"
codesign --force -s - "$app"
print "built $app"
