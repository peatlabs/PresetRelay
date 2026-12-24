#!/bin/zsh
# SPDX-License-Identifier: Apache-2.0
# Builds the package, runs the integration tests and asks the installed Odin2, Surge XT and Surge XT Effects.
# Reads ~/Library/Audio/Plug-Ins/Components; writes nothing outside .build. Needs those three plugins installed.
set -euo pipefail

here="${0:A:h}"
cd "$here/.."

# plugin name  lowest acceptable preset count  (installed: about 260, 2,933 and 277)
expected=(
  "Odin2" 250
  "Surge XT" 2800
  "Surge XT Effects" 270
)

echo "== build"
swift build

echo "== integration tests"
PRESETRELAY_IT=1 swift test --filter Integration

echo "== presetrelay-scan"
scan=".build/debug/presetrelay-scan"
failed=0
for ((i = 1; i <= ${#expected}; i += 2)); do
  name="${expected[i]}"
  minimum="${expected[i+1]}"
  out="$("$scan" --plugin "$name" --json)"
  count="$(/usr/bin/python3 -I -c '
import json, sys
doc = json.load(sys.stdin)
plugins = doc["plugins"]
if len(plugins) != 1 or plugins[0]["status"] != "ok":
    print(-1)
else:
    print(plugins[0]["counts"]["presets"])
' <<<"$out")"
  if (( count >= minimum )); then
    printf '%-18s %6d presets (need >= %d)  ok\n' "$name" "$count" "$minimum"
  else
    printf '%-18s %6d presets (need >= %d)  FAILED\n' "$name" "$count" "$minimum"
    failed=1
  fi
done

if (( failed )); then
  echo "integration failed" >&2
  exit 1
fi
echo "integration ok"
