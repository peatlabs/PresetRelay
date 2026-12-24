#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""PresetRelay manifest tool: the no-code way in (spec 4.1).
  manifest.py from-csv presets.csv manifest.json --name "My Synth" --id com.me.mysynth [--pack "Factory"]
  manifest.py check manifest.json
CSV columns (a header row; only name is required): name, id, category (path with '/'), tags (separated by ';'), creator, description, pack, origin.
Without an id column, ids are made from the origin, category and name (letters of any script are kept); keep them stable once published.
When two rows would get the same id, each gets a short hash of its own row, so an id never depends on row order. A name with no letters or digits
becomes "unnamed-<hash>". Both are generated fallback ids: give those rows an id column, because renaming a preset changes its hash. `check` warns about them.
Python 3 standard library only."""
import argparse, csv, hashlib, json, os, re, sys, unicodedata

SCHEMA = os.path.join(os.path.dirname(os.path.dirname(os.path.abspath(__file__))), "schema", "manifest.schema.json")

AUDITION = {"keyed", "drums", "keyswitch", "sequence", "arranger", "pad", "oneshot", "insert", "send", "generator"}
RIGHTS = {"free", "restricted", "private"}
ORIGINS = {"factory", "pack", "user", "cloud"}
ASK = {"allow", "ask", "deny"}
POLICY = {"analysis": ASK, "ai": ASK, "share": ASK, "render": ASK, "training": {"allow", "deny"}, "capture": {"allow", "deny"}}

def slug(s):
    return re.sub(r"[\W_]+", "-", s.lower()).strip("-") or "x"

FALLBACK_ID = re.compile(r"(^|/)unnamed-[0-9a-f]{8}$|-dup-[0-9a-f]{8}$")

# Characters that draw nothing although their category is not Cc, Cf, Zl or Zp. The joiners U+200C and U+200D are kept.
BLANKS = {0x034F, 0x115F, 0x1160, 0x2800, 0x3164, 0xFFA0, 0xFFFC, *range(0x180B, 0x1810)}

def hidden_in_id(pid):
    """True for an id with a control, bidirectional or invisible character, which a host drops."""
    return any(ord(c) in BLANKS or (unicodedata.category(c) in ("Cc", "Cf", "Zl", "Zp") and c not in "\u200c\u200d")
               for c in pid)

def row_hash(row):
    """A short hash of the row's own content, the same wherever the row sits in the file."""
    text = json.dumps({k: (v or "").strip() for k, v in sorted(row.items()) if k}, sort_keys=True, ensure_ascii=False)
    return hashlib.sha256(text.encode("utf-8")).hexdigest()[:8]

def from_csv(a):
    drafts, skipped = [], 0
    with open(a.csv, newline="", encoding="utf-8-sig") as f:
        for row in csv.DictReader(f):
            name = (row.get("name") or "").strip()
            if not name:
                skipped += 1
                continue
            origin = (row.get("origin") or "factory").strip() or "factory"
            cat = [c.strip() for c in (row.get("category") or "").split("/") if c.strip()]
            given = (row.get("id") or "").strip()
            base = given or "/".join([origin] + [slug(c) for c in cat] + [slug(name)])
            drafts.append((row, name, origin, cat, given, base))
    counts = {}
    for d in drafts:
        counts[d[5]] = counts.get(d[5], 0) + 1
    presets, seen, fallback = [], set(), 0
    for row, name, origin, cat, given, base in drafts:
        pid = base
        if not given and pid.rsplit("/", 1)[-1] == "x":      # the name has no letters or digits
            pid = pid[:-1] + "unnamed-" + row_hash(row); fallback += 1
        elif counts[base] > 1 and not given:
            pid = f"{base}-dup-{row_hash(row)}"; fallback += 1
        n = 2
        while pid in seen:                                   # identical rows, or a repeated id column: order cannot matter for identical rows
            pid, n, fallback = f"{pid.rsplit('-#', 1)[0]}-#{n}", n + 1, fallback + 1
        seen.add(pid)
        rec = {"id": pid, "name": name, "origin": origin}
        if cat: rec["categories"] = [cat]
        tags = [t.strip() for t in re.split(r"[;|]", row.get("tags") or "") if t.strip()]
        if tags: rec["tags"] = tags
        for key in ("creator", "description"):
            if (row.get(key) or "").strip(): rec[key] = row[key].strip()
        pack = (row.get("pack") or a.pack or "").strip()
        if pack: rec["pack"] = {"id": slug(pack), "name": pack}
        presets.append(rec)
    if skipped: print(f"warning: skipped {skipped} row(s) with an empty name", file=sys.stderr)
    if fallback: print(f"warning: {fallback} row(s) got a generated fallback id (empty slug or a repeated id); add an id column so ids stay stable", file=sys.stderr)
    rev = hashlib.sha256(json.dumps(presets, sort_keys=True).encode()).hexdigest()[:16]
    doc = {"relay": 1, "plugin": {"name": a.name, "id": a.id}, "revision": rev, "presets": presets}
    with open(a.out, "w", encoding="utf-8") as f:
        json.dump(doc, f, indent=2, ensure_ascii=False)
    print(f"wrote {a.out}: {len(presets)} presets, revision {rev}")
    return 0

def builtin_checks(doc, bad):
    """Structural checks used when the jsonschema module is missing; covers the common mistakes, not every schema rule."""
    if doc.get("relay") != 1: bad('"relay" must be the integer 1')
    plug = doc.get("plugin")
    if not isinstance(plug, dict): bad('"plugin" must be an object with a name and an id')
    elif not plug.get("name") or not plug.get("id"): bad('"plugin" needs a name and an id')
    elif "startupMs" in plug and not (isinstance(plug["startupMs"], int) and not isinstance(plug["startupMs"], bool) and 0 <= plug["startupMs"] <= 600000):
        bad('"plugin.startupMs" must be an integer from 0 to 600000')
    if "policy" in doc: check_policy(doc["policy"], "plugin policy", bad)
    for i, pack in enumerate(doc.get("packs", []) if isinstance(doc.get("packs"), list) else []):
        if not isinstance(pack, dict): bad(f"pack {i + 1}: not an object"); continue
        check_rights(pack.get("rights"), f"pack {i + 1}", bad)
        check_policy(pack.get("policy"), f"pack {i + 1} policy", bad)
    presets = doc.get("presets")
    if not isinstance(presets, list) or not presets:
        bad('"presets" must be a non-empty list'); return
    for i, p in enumerate(presets):
        where = f"preset {i + 1} ({p.get('name', '?') if isinstance(p, dict) else '?'})"
        if not isinstance(p, dict): bad(f"{where}: not an object"); continue
        if not isinstance(p.get("name"), str) or not p.get("name"): bad(f"{where}: missing name")
        if "origin" in p and p["origin"] not in ORIGINS: bad(f"{where}: origin must be one of {sorted(ORIGINS)}")
        for c in p.get("categories", []) if isinstance(p.get("categories"), list) else []:
            if not (isinstance(c, list) and c and all(isinstance(x, str) for x in c)): bad(f"{where}: each category is a path (list of strings)")
        if "tags" in p and not (isinstance(p["tags"], list) and all(isinstance(t, str) for t in p["tags"])): bad(f"{where}: tags must be a list of strings")
        if "rating" in p and not (isinstance(p["rating"], int) and not isinstance(p["rating"], bool) and 0 <= p["rating"] <= 5): bad(f"{where}: rating must be an integer 0-5")
        if "rights" in p: check_rights(p["rights"], where, bad)
        if "policy" in p: check_policy(p["policy"], f"{where} policy", bad)
        if "audition" in p:
            if not isinstance(p["audition"], dict): bad(f"{where}: audition must be an object")
            elif p["audition"].get("kind") not in AUDITION | {None}: bad(f"{where}: audition.kind must be one of {sorted(AUDITION)}")

def check_rights(r, where, bad):
    if r is None: return
    if not isinstance(r, dict): bad(f"{where}: rights must be an object"); return
    if r.get("level") not in RIGHTS: bad(f"{where}: rights.level must be one of {sorted(RIGHTS)}")
    if "acquire" in r and not (isinstance(r["acquire"], str) and r["acquire"].startswith("https://")): bad(f"{where}: rights.acquire must be an https:// URL")

def check_policy(pol, where, bad):
    if pol is None: return
    if not isinstance(pol, dict): bad(f"{where}: must be an object"); return
    for key, value in pol.items():
        allowed = POLICY.get(key)
        if allowed is not None and value not in allowed: bad(f"{where}: {key} must be one of {sorted(allowed)}")

def schema_checks(doc, bad):
    import jsonschema
    schema = json.load(open(SCHEMA, encoding="utf-8"))
    for e in sorted(jsonschema.Draft202012Validator(schema).iter_errors(doc), key=lambda e: list(map(str, e.absolute_path))):
        bad(f"{'/'.join(map(str, e.absolute_path)) or '(root)'}: {e.message[:200]}")

def check(a):
    problems = []
    def bad(msg): problems.append(msg)
    try:
        with open(a.manifest, encoding="utf-8") as f: doc = json.load(f)
    except Exception as e:
        print("FAIL  not valid JSON:", e); return 1
    if not isinstance(doc, dict):
        print("FAIL  the manifest must be a JSON object"); return 1
    try:
        schema_checks(doc, bad); how = "schema/manifest.schema.json"
    except ImportError:
        print("note: the jsonschema module is not installed; using the built-in checks, which are less complete")
        builtin_checks(doc, bad); how = "built-in checks"
    except OSError as e:
        print(f"FAIL  cannot read the schema: {e}"); return 1
    presets = doc.get("presets") if isinstance(doc.get("presets"), list) else []
    ids, warnings = set(), []
    for i, p in enumerate(presets):
        if not isinstance(p, dict): continue
        pid, where = p.get("id"), f"preset {i + 1} ({p.get('name', '?')})"
        if not isinstance(pid, str) or not pid: bad(f"{where}: missing id")
        elif len(pid.encode("utf-8", "surrogatepass")) > 512: bad(f"{where}: id over 512 bytes (hosts drop it)")
        elif "\x00" in pid: bad(f"{where}: id contains NUL (refused)")
        elif pid in ids: bad(f"{where}: duplicate id {pid}")
        else:
            ids.add(pid)
            if FALLBACK_ID.search(pid): warnings.append(f"{where}: generated fallback id {pid}; give the preset an id of its own so it stays stable")
            if hidden_in_id(pid): warnings.append(f"{where}: id {pid!r} has a hidden or control character; hosts drop it")
            if pid.startswith("/"): warnings.append(f"{where}: id starts with '/'; ids are keys, not file paths")
    for i, c in enumerate(doc.get("collections") if isinstance(doc.get("collections"), list) else []):
        if not isinstance(c, dict): continue
        ref = c.get("presetIds")
        if not isinstance(c.get("id"), str) or not c["id"] or len(c["id"].encode("utf-8", "surrogatepass")) > 512 or "\x00" in c["id"]: bad(f"collection {i + 1} ({c.get('name', '?')}): id must be 1 to 512 bytes without NUL")
        for pid in ref if isinstance(ref, list) else []:
            if pid not in ids: bad(f"collection {i + 1} ({c.get('name', '?')}): presetId {pid!r} is not in presets")
    for m in warnings[:40]: print("WARN ", m)
    if problems:
        for m in problems[:40]: print("FAIL ", m)
        print(f"{len(problems)} problem(s)"); return 1
    print(f"OK  {a.manifest}: {len(presets)} presets, ids unique and within limits ({how})")
    return 0

if __name__ == "__main__":
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = ap.add_subparsers(dest="cmd", required=True)
    c = sub.add_parser("from-csv"); c.add_argument("csv"); c.add_argument("out"); c.add_argument("--name", required=True); c.add_argument("--id", required=True); c.add_argument("--pack", default="")
    k = sub.add_parser("check"); k.add_argument("manifest")
    a = ap.parse_args()
    sys.exit(from_csv(a) if a.cmd == "from-csv" else check(a))
