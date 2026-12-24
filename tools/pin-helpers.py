#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Pin the PresetRelay helper files you copied into your project, and fail the build if one changes.
  pin-helpers.py pin   PresetRelay.swift PresetRelayCatalog.h ...   writes PRESETRELAY_PINS.txt (SHA-256 of each file) next to them
  pin-helpers.py verify                                                exits 1 if any pinned file differs, is missing, or a pin file is absent
  pin-helpers.py scan  <dir>                                           runs the safety gate (tools/check-helpers.sh) on your copy, if it can find it
Run `verify` in your build or CI. When you upgrade, read the diff against the new release, then `pin` again and commit the new pin file.
Python 3 standard library only."""
import hashlib, os, subprocess, sys

PIN = "PRESETRELAY_PINS.txt"

def sha(path):
    h = hashlib.sha256()
    with open(path, "rb") as f:
        for chunk in iter(lambda: f.read(65536), b""):
            h.update(chunk)
    return h.hexdigest()

def pin(files):
    if not files:
        print("give the helper files to pin"); return 2
    with open(PIN, "w") as f:
        f.write("# SHA-256 of the PresetRelay helper files this project uses. Written by pin-helpers.py; commit it. Review any change to these files before re-pinning.\n")
        for p in files:
            f.write(f"{sha(p)}  {p}\n"); print(f"pinned {p}")
    return 0

def verify():
    if not os.path.exists(PIN):
        print(f"FAIL: {PIN} not found (run `pin` first)"); return 1
    bad = 0
    for line in open(PIN):
        if line.startswith("#") or not line.strip():
            continue
        digest, path = line.strip().split("  ", 1)
        if not os.path.exists(path): print(f"FAIL: {path} is missing"); bad += 1
        elif sha(path) != digest: print(f"FAIL: {path} differs from its pinned hash; review the change, then re-pin"); bad += 1
        else: print(f"ok    {path}")
    return 1 if bad else 0

if __name__ == "__main__":
    cmd = sys.argv[1] if len(sys.argv) > 1 else ""
    if cmd == "pin": sys.exit(pin(sys.argv[2:]))
    if cmd == "verify": sys.exit(verify())
    if cmd == "scan" and len(sys.argv) > 2:
        gate = os.path.join(os.path.dirname(os.path.abspath(__file__)), "check-helpers.sh")
        sys.exit(subprocess.call([gate] + sys.argv[2:]))
    print(__doc__); sys.exit(2)
