#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Is this list of names a real preset list or a placeholder? (host/guide/HOSTING.md, "Placeholder preset lists")
  placeholders.py "Dexed A" "Brass 1" ...     prints REAL or PLACEHOLDER for the names given
  placeholders.py --test                       runs the built-in examples
Python 3 standard library only."""
import re, sys

GENERIC_EXACT = {"untitled", "default", "init", "initial", "empty", "none", "no preset", "new", "new patch", "new program",
                 "new performance", "basic", "program", "preset", "patch"}
WORD_NUMBER = re.compile(r"^(prog|program|preset|patch|slot|user|bank|set list slot|program ?change|midi program)\s*[-_#]?\s*\d+$")
MIDI_DESC = re.compile(r"^(program change )?midi channel \d+ program \d+$")

def is_generic(name):
    n = " ".join(name.strip().lower().split())
    return (n == "" or n.isdigit() or n in GENERIC_EXACT or re.fullmatch(r"<[^>]*>", n) is not None
            or WORD_NUMBER.match(n) is not None or MIDI_DESC.match(n) is not None or n.startswith("programchan"))

def is_placeholder_list(names):
    names = names[:32]
    if len(names) < 2:
        return True
    generic = sum(is_generic(n) for n in names)
    counts = {}
    for n in names:
        k = n.strip().lower(); counts[k] = counts.get(k, 0) + 1
    return generic >= 0.9 * len(names) or max(counts.values()) >= 0.9 * len(names)

def selftest():
    cases = [
        (["Untitled"], True),
        (["Untitled"] * 128, True),
        ([f"Prog {i}" for i in range(128)], True),
        ([f"Program {i:03d}" for i in range(1, 129)], True),
        ([f"ProgramChange{i}" for i in range(1, 129)], True),
        ([f"Set List Slot {i}" for i in range(10)], True),
        (["<disabled>"] * 20, True),
        ([f"MIDI Channel 0 Program {i}" for i in range(16)], True),
        ([f"ProgramChan... {i}" for i in range(20)], True),
        (["INIT", "Warm Pad", "Sub Rumble", "Glass Bell", "Dirty Bass", "Soft Keys"], False),
        (["Preset 1", "Warm Pad", "Sub Rumble", "Glass Bell", "Dirty Bass", "Soft Keys", "Choir Aahs", "Brass Hit", "Pluck", "Strings"], False),
        (["Piano", "Piano"], True),
        ([], True),
    ]
    bad = [(n[:3], want) for n, want in cases if is_placeholder_list(n) != want]
    print("ALL PASSED" if not bad else f"FAILED: {bad}")
    return 0 if not bad else 1

if __name__ == "__main__":
    if "--test" in sys.argv: sys.exit(selftest())
    print("PLACEHOLDER" if is_placeholder_list(sys.argv[1:]) else "REAL")
