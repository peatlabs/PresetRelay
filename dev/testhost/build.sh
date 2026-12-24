#!/usr/bin/env zsh
# SPDX-License-Identifier: Apache-2.0
# Builds the test hosts and unit tests into <repo>/build/testhost/ (testplugin tests into build/testplugin/).
#   dev/testhost/build.sh                  the standalone tests (no plugin needed): see STANDALONE below
#   dev/testhost/build.sh all              every test whose inputs are present (VST3_SDK is needed for vst3check)
#   dev/testhost/build.sh <name> [name...] named tests only
#   dev/testhost/build.sh --list           the names
# VST3_SDK=<dir>  Steinberg VST3 SDK folder (holds pluginterfaces/ and public.sdk/), for vst3check.
# The tests that need an installed plugin are listed with their plugin in dev/README.md.
set -euo pipefail

here=${0:A:h}
root=${here:h:h}
out="$root/build/testhost"
tp_out="$root/build/testplugin"
cpp=(clang++ -std=c++17 -O1 -I"$root/plugin/sdk/cpp")

STANDALONE=(header_test catalogtest markercheck fuzztest ctest vectors_cpp vectors_c hostagree prcatalogtest vectors_swift)
NEEDS_PLUGIN=(testhost statetest runlooptest referencetest leveltest insighttest controlstest qscontrols
              hosttest hosttest3 blobtest markertest)
ALL=($STANDALONE vst3check $NEEDS_PLUGIN)

usage() { print -u2 "usage: ${0:t} [all | --list | <name>...]"; exit 2; }

# swift_test <source> <output> [extra source...]
# A source with top-level statements is compiled as main.swift so that other files can join it.
swift_test() {
  local src=$1 dest=$2; shift 2
  local extra=("$@")
  mkdir -p "${dest:h}"
  if grep -q '^@main' "$src"; then
    swiftc -O -parse-as-library "$src" "${extra[@]}" -o "$dest"
  elif (( ${#extra} == 0 )); then
    swiftc -O "$src" -o "$dest"
  else
    local stage="$out/.stage/${dest:t}"
    mkdir -p "$stage"
    cp "$src" "$stage/main.swift"
    swiftc -O "$stage/main.swift" "${extra[@]}" -o "$dest"
  fi
}

# Host tests use the shared helpers in Support.swift unless the test defines its own.
host_swift() {
  local src=$1 dest=$2 extra=()
  if ! grep -q 'func cc(' "$src" && [[ -f $here/Support.swift ]]; then extra+=("$here/Support.swift"); fi
  swift_test "$src" "$dest" "${extra[@]}"
}

build_one() {
  local name=$1
  mkdir -p "$out" "$tp_out"
  case $name in
    header_test)  "${cpp[@]}" "$here/header_test.cpp" -o "$out/header_test" ;;
    catalogtest)  "${cpp[@]}" "$here/catalogtest.cpp" -o "$out/catalogtest" ;;
    markercheck)  "${cpp[@]}" -I"$root/plugin/relaycheck" "$here/markercheck.cpp" -o "$out/markercheck" -pthread ;;
    fuzztest)     "${cpp[@]}" -g -fsanitize=address,undefined "$here/fuzztest.cpp" -o "$out/fuzztest" ;;
    vectors_cpp)  "${cpp[@]}" "$here/vectors_cpp.cpp" -o "$out/vectors_cpp" ;;
    hostagree)    "${cpp[@]}" -I"$root/host/cpp" "$here/hostagree.cpp" -o "$out/hostagree" -pthread ;;
    vectors_c)    "${cpp[@]}" -I"$root/plugin/sdk/c" "$root/plugin/sdk/c/preset_relay.cpp" "$here/vectors_c.cpp" -o "$out/vectors_c" -pthread ;;
    ctest)
      clang -O1 -I"$root/plugin/sdk/c" -c "$here/ctest.c" -o "$out/ctest.o"
      "${cpp[@]}" -I"$root/plugin/sdk/c" "$root/plugin/sdk/c/preset_relay.cpp" "$out/ctest.o" -o "$out/ctest"
      ;;
    prcatalogtest) swift_test "$here/prcatalogtest.swift" "$out/prcatalogtest" "$root/plugin/sdk/swift/PresetRelay.swift" ;;
    vectors_swift) swift_test "$here/vectors_swift.swift" "$out/vectors_swift" "$root/plugin/sdk/swift/PresetRelay.swift" ;;
    vst3check)
      local sdk=${VST3_SDK:-}
      if [[ -z $sdk || ! -f $sdk/pluginterfaces/base/funknown.h ]]; then
        print -u2 "skip vst3check: set VST3_SDK to the VST3 SDK folder"
        return 0
      fi
      "${cpp[@]}" -I"$root/plugin/sdk/vst3" -I"$sdk" "$here/vst3check.cpp" \
        "$sdk/pluginterfaces/base/funknown.cpp" "$sdk/pluginterfaces/base/coreiids.cpp" \
        "$sdk/public.sdk/source/vst/vstinitiids.cpp" -framework CoreFoundation -o "$out/vst3check"
      ;;
    testhost|statetest|runlooptest|referencetest|leveltest|insighttest|controlstest|qscontrols|markertest)
      host_swift "$here/$name.swift" "$out/$name" ;;
    hosttest)  host_swift "$root/dev/testplugin/hosttest.swift" "$tp_out/hosttest" ;;
    hosttest3) host_swift "$root/dev/testplugin/v3/hosttest3.swift" "$tp_out/hosttest3" ;;
    blobtest)  host_swift "$root/dev/testplugin/v3/blobtest.swift" "$tp_out/blobtest" ;;
    *) print -u2 "unknown test: $name"; usage ;;
  esac
  print "built $name"
}

case "${1:-}" in
  -h|--help) usage ;;
  --list) print -l -- $ALL; exit 0 ;;
  all) targets=($ALL) ;;
  "") targets=($STANDALONE) ;;
  *) targets=("$@") ;;
esac
for t in $targets; do build_one "$t"; done
rm -rf "$out/.stage"
