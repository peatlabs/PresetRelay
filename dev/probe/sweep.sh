#!/usr/bin/env zsh
# SPDX-License-Identifier: Apache-2.0
# Runs the probe over every installed instrument Audio Unit, in each load mode, and writes one JSON line per plugin and mode.
#
# Build the probe first:   swiftc -O dev/probe/probe.swift -o build/probe
# Make the input:          build/probe list > dev/probe/components.txt
#   input line:  "<type hex> <sub hex> <mfr hex> | <maker> | <name> | v2=<bool>"
# Output (OUT):            {"maker":"...","name":"...","probe":{...}}, or {"error":"crash-or-hang"} when one run
#                          dies or takes longer than 25 s. `done` is written to dev/probe/sweep.done at the end.
#
# usage: dev/probe/sweep.sh
# environment: PROBE (default build/probe), COMPONENTS (default dev/probe/components.txt),
#              OUT (default dev/probe/results.jsonl), MODES (default "outproc inproc")
set -euo pipefail

if (( $# > 0 )); then
  print -u2 "usage: ${0:t} (no arguments; see the header for the environment variables)"
  exit 2
fi

here=${0:A:h}
root=${here:h:h}
probe=${PROBE:-$root/build/probe}
input=${COMPONENTS:-$here/components.txt}
out=${OUT:-$here/results.jsonl}
modes=(${=MODES:-outproc inproc})
limit_tenths=250

if [[ ! -x $probe ]]; then
  print -u2 "error: $probe is missing; build it with: swiftc -O dev/probe/probe.swift -o build/probe"
  exit 2
fi
if [[ ! -f $input ]]; then
  print -u2 "error: $input is missing; make it with: build/probe list > dev/probe/components.txt"
  exit 2
fi

json_escape() {
  local s=$1
  s=${s//\\/\\\\}
  s=${s//\"/\\\"}
  print -r -- "$s"
}

# run_one <type> <sub> <mfr> <mode>: prints the probe's last JSON line, nothing if it failed or ran too long.
run_one() {
  local tmp waited=0 pid
  tmp=$(mktemp)
  "$probe" one "$@" >"$tmp" 2>/dev/null &
  pid=$!
  while kill -0 "$pid" 2>/dev/null; do
    if (( waited >= limit_tenths )); then kill -9 "$pid" 2>/dev/null || true; break; fi
    sleep 0.1
    waited=$(( waited + 1 ))
  done
  wait "$pid" 2>/dev/null || true
  grep '^{' "$tmp" | tail -1 || true
  rm -f "$tmp"
}

: > "$out"
while IFS='|' read -r ids maker name _; do
  ids=(${=ids})
  for mode in $modes; do
    result=$(run_one "${ids[1]}" "${ids[2]}" "${ids[3]}" "$mode")
    [[ -n $result ]] || result='{"error":"crash-or-hang"}'
    maker=${maker## }; maker=${maker%% }
    name=${name## }; name=${name%% }
    print -r -- "{\"maker\":\"$(json_escape "$maker")\",\"name\":\"$(json_escape "$name")\",\"probe\":$result}" >> "$out"
  done
done < "$input"
print done > "$here/sweep.done"
