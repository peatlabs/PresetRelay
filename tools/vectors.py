#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Language-neutral checks for a PresetRelay implementation, using the schema and the fixed test examples in test-vectors/.
  vectors.py schema-selftest             the schema is valid, every valid example passes it and every invalid example fails it, every message
                                         definition has at least one of each, and the dialogue is self-consistent
  vectors.py validate-log <file>         validate every request/reply recorded by `relaycheck <plugin> --log <file>` against schema/protocol.schema.json
  vectors.py replay <command> [args...]  run the dialogue in test-vectors/dialogue.json against YOUR implementation
       <command> reads one JSON request per line on stdin and writes one JSON reply per line on stdout, built on test-vectors/catalog.fixture.json
       (see dev/testhost/vectors_cpp.cpp and dev/testhost/vectors_swift.swift for two small examples). Works for any language, on any platform.
Needs Python 3 and the `jsonschema` package for the schema commands; `replay` needs only the standard library."""
import glob, json, os, re, subprocess, sys

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
SCHEMA = os.path.join(ROOT, "schema", "protocol.schema.json")
VEC = os.path.join(ROOT, "test-vectors")
REPLY_DEF = {"hello": "replyHello", "list": "replyList", "get": "replyGet", "collections": "replyCollections", "collection": "replyCollection", "load": "replyLoad",
             "current": "replyCurrent", "entitled": "replyEntitled", "events": "replyEvents", "params": "replyParams", "exportState": "replyExportState", "referenceState": "replyReferenceState"}

def id_strings(doc, key=None, parent=None):
    """Yields every string in a message that the spec treats as an id (at most 512 bytes of UTF-8, no NUL, spec 5.2).
    plugin.id and parameter ids are free strings and are skipped."""
    if isinstance(doc, dict):
        for k, v in doc.items():
            if k == "entitled" and isinstance(v, dict):
                yield from v.keys()
            elif k == "id" and isinstance(v, str) and key not in ("plugin", "parameters"):
                yield v
            elif k in ("presetIds", "uses", "ids", "packs") and isinstance(v, list):
                yield from (x for x in v if isinstance(x, str))
                yield from id_strings([x for x in v if not isinstance(x, str)], k, doc)
            elif k == "pack" and isinstance(v, str):
                yield v
            else:
                yield from id_strings(v, k, doc)
    elif isinstance(doc, list):
        for x in doc:
            yield from id_strings(x, key, parent)

def byte_problems(doc):
    """The id rules JSON Schema cannot count: UTF-8 bytes, not characters."""
    out = []
    for s in id_strings(doc):
        n = len(s.encode("utf-8", "surrogatepass"))
        if n > 512: out.append(f"id of {n} bytes (limit 512): {s[:20]!r}...")
        if "\x00" in s: out.append(f"id contains NUL: {s[:20]!r}")
        if not s: out.append("empty id")
    return out

def validator(defname):
    import jsonschema
    schema = json.load(open(SCHEMA))
    return jsonschema.Draft202012Validator({"$ref": f"#/$defs/{defname}", "$defs": schema["$defs"]})

def check_reply(op, reply):
    """Returns a list of problems (empty = fine) for one reply to a request with this op."""
    if not isinstance(reply, dict): return ["reply is not a JSON object"]
    if reply.get("ok") is False: defname = "errorReply"
    elif reply.get("ok") is True and isinstance(op, str) and op.startswith("vendor."): return byte_problems(reply)   # vendor replies have no schema (spec 10)
    elif reply.get("ok") is True and op in REPLY_DEF: defname = REPLY_DEF[op]
    else: return [f"reply has no usable ok for op {op!r}"]
    return [f"{'/'.join(map(str, e.absolute_path)) or '(root)'}: {e.message}" for e in validator(defname).iter_errors(reply)] + byte_problems(reply)

def schema_selftest():
    import jsonschema
    schema = json.load(open(SCHEMA)); jsonschema.Draft202012Validator.check_schema(schema)
    defs = schema["$defs"]
    bad = 0
    seen = {"valid": set(), "invalid": set()}
    for kind, expect_ok in (("valid", True), ("invalid", False)):
        for path in sorted(glob.glob(os.path.join(VEC, "messages", kind, "*.json"))):
            name = os.path.basename(path).split(".")[0]          # <definition>.<number>.json
            label = f"{kind}/{os.path.basename(path)}"
            if name not in defs:
                print(f"  FAIL {label}  (no definition {name!r} in the schema)"); bad += 1; continue
            seen[kind].add(name)
            doc = json.load(open(path))
            errors = [e.message for e in validator(name).iter_errors(doc)] + byte_problems(doc)
            ok = (not errors) == expect_ok
            print(("  PASS " if ok else "  FAIL ") + label + ("" if ok else f"  ({errors[0] if errors else 'passed but should fail'})"))
            bad += 0 if ok else 1
    for name in sorted(set(REPLY_DEF.values()) | {"request", "errorReply"}):
        for kind in ("valid", "invalid"):
            if name not in seen[kind]:
                print(f"  FAIL no {kind} example for {name}"); bad += 1
    for problem in dialogue_problems():
        print("  FAIL dialogue.json: " + problem); bad += 1
    print("ALL PASSED" if not bad else f"{bad} FAILED"); return 1 if bad else 0

def dialogue_problems():
    """A $ref must point at a $capture made in an earlier step; every step needs a name, a request and a reply."""
    out, caps = [], set()
    def refs(x):
        if isinstance(x, dict):
            if "$ref" in x: yield x["$ref"]
            for v in x.values(): yield from refs(v)
        elif isinstance(x, list):
            for v in x: yield from refs(v)
    def captures(x):
        if isinstance(x, dict):
            if "$capture" in x: yield x["$capture"]
            for v in x.values(): yield from captures(v)
        elif isinstance(x, list):
            for v in x: yield from captures(v)
    for i, step in enumerate(json.load(open(os.path.join(VEC, "dialogue.json")))["steps"], 1):
        if not all(k in step for k in ("name", "request", "reply")): out.append(f"step {i} needs name, request and reply"); continue
        for r in refs(step["request"]):
            if r not in caps: out.append(f"step {i}: request uses {r!r} before it is captured")
        for r in refs(step["reply"]):
            if r not in caps: out.append(f"step {i}: reply uses {r!r} before it is captured")
        caps |= set(captures(step["reply"]))
    return out

def validate_log(path):
    n = bad = 0; skipped = 0
    for line in open(path):
        rec = json.loads(line)
        try: req = json.loads(rec["request"])
        except Exception: skipped += 1; continue                       # deliberately malformed requests in the conformance run
        if not isinstance(req, dict) or not isinstance(req.get("op"), str) or not rec["reply"]: skipped += 1; continue
        try: reply = json.loads(rec["reply"])
        except Exception: print("  FAIL reply is not JSON for", rec["request"][:80]); bad += 1; continue
        problems = check_reply(req["op"], reply); n += 1
        if problems:
            bad += 1; print(f"  FAIL op={req['op']}: {problems[0]}   (request {rec['request'][:70]})")
    print(f"{n} replies checked against the schema ({skipped} malformed or empty exchanges skipped): " + ("ALL VALID" if not bad else f"{bad} INVALID")); return 1 if bad else 0

def expand(x, caps):
    """Fills a request: {"$ref":"name"} becomes a captured value, {"$repeat":["é",256,"a"]} becomes "é"*256+"a"."""
    if isinstance(x, dict):
        if "$ref" in x: return caps[x["$ref"]]
        if "$repeat" in x: s, n, *tail = x["$repeat"]; return s * n + "".join(tail)
        return {k: expand(v, caps) for k, v in x.items()}
    if isinstance(x, list): return [expand(v, caps) for v in x]
    return x

def match(expected, actual, caps, path="reply"):
    """Subset matching: every key in `expected` must match; extra keys in `actual` are fine.
    Matchers: {"$any":true} {"$type":..} {"$regex":..} {"$contains":[..]} {"$absent":true}
              {"$capture":"c1"} stores the actual value (any type) as c1; {"$ref":"c1"} requires equality with a stored value."""
    if isinstance(expected, dict):
        if "$any" in expected: return []
        if "$capture" in expected: caps[expected["$capture"]] = actual; return []
        if "$ref" in expected:
            if expected["$ref"] not in caps: return [f"{path}: no captured value {expected['$ref']!r}"]
            return [] if caps[expected["$ref"]] == actual else [f"{path}: expected {caps[expected['$ref']]!r}, got {actual!r}"]
        if "$type" in expected:
            t = {"string": str, "number": (int, float), "integer": int, "boolean": bool, "array": list, "object": dict}[expected["$type"]]
            return [] if isinstance(actual, t) and not (t is int and isinstance(actual, bool)) else [f"{path}: expected {expected['$type']}, got {actual!r}"]
        if "$regex" in expected: return [] if isinstance(actual, str) and re.search(expected["$regex"], actual) else [f"{path}: {actual!r} does not match {expected['$regex']}"]
        if "$contains" in expected:
            return [] if isinstance(actual, list) and all(x in actual for x in expected["$contains"]) else [f"{path}: expected to contain {expected['$contains']}, got {actual!r}"]
        if not isinstance(actual, dict): return [f"{path}: expected an object, got {actual!r}"]
        out = []
        for k, v in expected.items():
            if isinstance(v, dict) and v.get("$absent"):
                if k in actual: out.append(f"{path}.{k}: should be absent, got {actual[k]!r}")
            elif k not in actual: out.append(f"{path}.{k}: missing")
            else: out += match(v, actual[k], caps, f"{path}.{k}")
        return out
    if isinstance(expected, list):
        if not isinstance(actual, list) or len(actual) != len(expected): return [f"{path}: expected {len(expected)} items, got {actual!r}"]
        return [e for a, b, i in zip(expected, actual, range(len(expected))) for e in match(a, b, caps, f"{path}[{i}]")]
    return [] if expected == actual else [f"{path}: expected {expected!r}, got {actual!r}"]

def replay(cmd):
    steps = json.load(open(os.path.join(VEC, "dialogue.json")))["steps"]
    proc = subprocess.Popen(cmd, stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True, bufsize=1)
    bad, caps = 0, {}
    for i, step in enumerate(steps, 1):
        try: request = expand(step["request"], caps)
        except KeyError: print(f"  FAIL step {i} ({step['name']}): request needs a value captured in an earlier step"); bad += 1; continue
        try: proc.stdin.write(json.dumps(request) + "\n"); proc.stdin.flush()
        except BrokenPipeError: print(f"  FAIL step {i} ({step['name']}): the program exited"); bad += 1; break
        line = proc.stdout.readline()
        try: reply = json.loads(line)
        except Exception: print(f"  FAIL step {i} ({step['name']}): reply is not JSON: {line!r}"); bad += 1; continue
        problems = match(step["reply"], reply, caps)
        print(("  PASS " if not problems else "  FAIL ") + f"step {i}: {step['name']}" + ("" if not problems else f"\n         {problems[0]}\n         got {line.strip()[:200]}"))
        bad += 1 if problems else 0
    try: proc.stdin.close()
    except BrokenPipeError: pass
    proc.wait(timeout=10)
    print("ALL PASSED" if not bad else f"{bad} FAILED"); return 1 if bad else 0

if __name__ == "__main__":
    c = sys.argv[1] if len(sys.argv) > 1 else ""
    if c == "schema-selftest": sys.exit(schema_selftest())
    if c == "validate-log" and len(sys.argv) > 2: sys.exit(validate_log(sys.argv[2]))
    if c == "replay" and len(sys.argv) > 2: sys.exit(replay(sys.argv[2:]))
    print(__doc__); sys.exit(2)
