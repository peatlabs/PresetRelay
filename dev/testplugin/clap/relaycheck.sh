#!/usr/bin/env zsh
# SPDX-License-Identifier: Apache-2.0
# Builds PRTestCLAP.clap and runs build/relaycheck against it twice: once expecting a clean pass (the locked preset is refused),
# once with PRTEST_LEAK=1 expecting failures in the protection check. Skipped when CLAP_INCLUDE does not hold clap/clap.h.
set -euo pipefail
here=${0:A:h}
root=${here:h:h:h}
if [[ ! -f ${CLAP_INCLUDE:-}/clap/clap.h ]]; then
  print "skipped: set CLAP_INCLUDE to the folder containing clap/clap.h to run the CLAP relaycheck tests"
  exit 0
fi
"$here/build.sh"
plugin="$root/build/testplugin/PRTestCLAP.clap"
"$root/build/relaycheck" "$plugin"
out=$("$root/build/relaycheck" "$plugin" 2>&1) || { print -u2 "error: the clean run failed"; exit 1; }
[[ $out == *"protection (presets the user does not own)"* && $out != *"  skip  protection"* ]] || {
  print -u2 "error: the protection check did not run"; exit 1; }
if leak=$(PRTEST_LEAK=1 "$root/build/relaycheck" "$plugin" 2>&1); then
  print -u2 "error: relaycheck passed a plugin that leaks a preset the user does not own"; exit 1
fi
print -r -- "$leak" | grep -E "FAIL|passed,"
print "ok: the leaking build was caught"
