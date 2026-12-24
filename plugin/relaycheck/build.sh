#!/usr/bin/env zsh
# SPDX-License-Identifier: Apache-2.0
# Builds relaycheck (macOS) into <repo>/build/relaycheck. Audio Unit support is always built in.
#   VST3_SDK=<dir>      Steinberg VST3 SDK folder (holds pluginterfaces/ and public.sdk/; JUCE ships one under
#                       modules/*/format_types/VST3_SDK)
#   CLAP_INCLUDE=<dir>  folder that contains clap/clap.h (github.com/free-audio/clap, include/)
# Without them the usual install locations are searched; a format whose headers are not found is left out.
set -euo pipefail

if (( $# > 0 )); then
  print -u2 "usage: ${0:t} (no arguments; set VST3_SDK and CLAP_INCLUDE in the environment)"
  exit 2
fi

here=${0:A:h}
root=${here:h:h}
out="$root/build"
inc=(-I"$root/plugin/sdk/cpp" -I"$root/plugin/sdk/vst3" -I"$root/plugin/sdk/clap")
src=("$here/relaycheck.mm")

# pick <variable name> <marker file> <candidate...>
# Prints the first folder that holds the marker. A variable that is set must be right.
pick() {
  local var=$1 marker=$2; shift 2
  local set_to=${(P)var:-}
  if [[ -n $set_to ]]; then
    if [[ -f $set_to/$marker ]]; then print -r -- "$set_to"; return 0; fi
    print -u2 "error: $var=$set_to does not contain $marker"
    return 1
  fi
  local c
  for c in "$@"; do
    if [[ -f $c/$marker ]]; then print -r -- "$c"; return 0; fi
  done
  return 0
}

vst3=$(pick VST3_SDK pluginterfaces/base/funknown.h \
  /usr/local/include/vst3sdk /opt/homebrew/include/vst3sdk "$HOME/vst3sdk" "$root/../vst3sdk")
if [[ -n $vst3 ]]; then
  inc+=(-I"$vst3")
  src+=("$vst3/pluginterfaces/base/funknown.cpp" "$vst3/pluginterfaces/base/coreiids.cpp"
        "$vst3/public.sdk/source/vst/vstinitiids.cpp")
  print "VST3 support: $vst3"
else
  print "VST3 support: off (set VST3_SDK to the VST3 SDK folder to turn it on)"
fi

clap=$(pick CLAP_INCLUDE clap/clap.h /usr/local/include /opt/homebrew/include "$HOME/clap/include" \
  "$root/../clap/include")
if [[ -n $clap ]]; then
  inc+=(-I"$clap")
  print "CLAP support: $clap"
else
  print "CLAP support: off (set CLAP_INCLUDE to the folder containing clap/clap.h to turn it on)"
fi

mkdir -p "$out"
clang++ -std=c++17 -O1 -fobjc-arc -ObjC++ "${inc[@]}" "${src[@]}" \
  -framework Foundation -framework AVFoundation -framework AudioToolbox -framework CoreFoundation \
  -o "$out/relaycheck"
print "built $out/relaycheck"
