#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Tests for tools/manifest.py from-csv and check. Run: python3 tools/test_manifest.py"""
import contextlib, csv, io, json, os, subprocess, sys, tempfile

TOOL = os.path.join(os.path.dirname(os.path.abspath(__file__)), "manifest.py")
failed = 0

def run(*args):
    p = subprocess.run([sys.executable, TOOL, *args], capture_output=True, text=True, encoding="utf-8")
    return p.returncode, p.stdout, p.stderr

def make(d, rows, name):
    path = os.path.join(d, name + ".csv")
    with open(path, "w", newline="", encoding="utf-8") as f:
        w = csv.DictWriter(f, fieldnames=["name", "category", "id"]); w.writeheader(); w.writerows(rows)
    out = os.path.join(d, name + ".json")
    rc, _, err = run("from-csv", path, out, "--name", "T", "--id", "com.t.t")
    assert rc == 0, err
    return {p["name"]: p["id"] for p in json.load(open(out, encoding="utf-8"))["presets"]}, err, out

def expect(ok, label):
    global failed
    print(("  PASS " if ok else "  FAIL ") + label)
    failed += 0 if ok else 1

with tempfile.TemporaryDirectory() as d:
    rows = [{"name": n, "category": "Pads", "id": ""} for n in ["シンセ", "Пад", "Café", "Cafe", "Warm"]]
    ids, err, out = make(d, rows, "a")
    expect(len(set(ids.values())) == 5, "non-ASCII names give distinct ids")
    expect(ids["Café"] == "factory/pads/café" and ids["Cafe"] == "factory/pads/cafe", "letters of any script are kept")
    expect(ids["シンセ"] == "factory/pads/シンセ", "Japanese name is its own slug")
    ids2, _, _ = make(d, list(reversed(rows)), "b")
    expect(ids == ids2, "ids do not depend on row order")

    clash = [{"name": "Warm Pad", "category": "A", "id": ""}, {"name": "Warm  Pad!", "category": "A", "id": ""}]
    ids, err, out = make(d, clash, "c")
    ids2, _, _ = make(d, list(reversed(clash)), "c2")
    expect(ids == ids2 and len(set(ids.values())) == 2, "colliding slugs get ids that do not depend on row order")
    expect("fallback" in err, "from-csv warns about generated fallback ids")
    rc, so, _ = run("check", out)
    expect(rc == 0 and "WARN" in so and "fallback" in so, "check warns on a fallback id and still passes")

    emoji, err, out = make(d, [{"name": "🎹", "category": "", "id": ""}], "e")
    expect(emoji["🎹"].split("/")[-1].startswith("unnamed-"), "a name with no letters gets an unnamed-<hash> id")
    rc, so, _ = run("check", out)
    expect("WARN" in so, "check warns on unnamed-<hash>")

    given, err, out = make(d, [{"name": "x", "category": "", "id": "mine/1"}], "g")
    rc, so, _ = run("check", out)
    expect(given["x"] == "mine/1" and "WARN" not in so and not err, "explicit ids raise no warning")

    hidden, err, out = make(d, [{"name": "x", "category": "", "id": "a\u00adb"}], "h")
    rc, so, _ = run("check", out)
    expect(rc == 0 and "hidden" in so, "check warns on an id a host drops and still passes")

    skip = os.path.join(d, "s.csv")
    open(skip, "w", encoding="utf-8").write("name,id\n,a\nOk,b\n")
    rc, _, err = run("from-csv", skip, os.path.join(d, "s.json"), "--name", "T", "--id", "com.t.t")
    expect(rc == 0 and "skipped 1 row" in err, "empty-name rows are reported")

print("ALL PASSED" if not failed else f"{failed} FAILED")
sys.exit(1 if failed else 0)
