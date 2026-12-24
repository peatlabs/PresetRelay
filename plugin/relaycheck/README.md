# relaycheck: does my PresetRelay implementation conform?

One command, any plugin format. It opens the plugin the way a host would, speaks the right doorway and runs the same checks for every
format (`checks.h`, which follow spec appendix A and `plugin/guide/IMPLEMENTING.md` section 9).

```
plugin/relaycheck/build.sh
build/relaycheck <plugin> [--no-load] [--no-throttle] [--wait seconds] [--log file]
```
`build.sh` builds `build/relaycheck` (macOS). Set `VST3_SDK` and `CLAP_INCLUDE` to the SDK header folders to include VST3 and CLAP
support; otherwise the usual install folders are searched and a format without headers is left out.

`<plugin>` is a `.vst3`, a `.clap`, a `.component` (Audio Unit v2: the tool tests the installed, registered copy with that identity, so
install your build first), or an `.app` / `.appex` containing an Audio Unit v3 extension (installed, so the system knows it).
`--wait` is how long to wait for a plugin that reports `building:true` (default 60 s). `--log` appends every request and reply to a file
as JSON lines; `python3 tools/vectors.py validate-log <file>` checks them against the schema.

| Check group | What it proves |
|---|---|
| hello | an integer `relay`, a level, an ops list with at least `hello`, `list` and `get`, a revision, sane limits (`timeoutMs` 30000 when absent), `v` ignored; while `building:true` every op except `hello` and `events` answers `busy` and the revision changes once built |
| list | paging to the end without a repeated cursor; unique ids of 1 to 512 bytes without NUL; every reply carries a `revision` equal to hello's and constant between pages; no page above `pageMax`; `counts.presets` equals the records listed; `limit` below 1 or not an integer is `bad_request` and a large one is clamped; `fields` keeps `id` and `name`; a cursor the plugin did not issue is `bad_request`; no absolute path in `location.uri`, `preview.audio` or file `requires` |
| get | the same id comes back; scalar keys present in both `list` and `get` are equal; unknown id `not_found`; missing id, an id with a NUL and an id over 512 bytes (counted in bytes) are `bad_request` |
| collections | omitted from `ops` means `unsupported`; otherwise unique collections without `presetIds`, and `collection` returns `{collection:{id, presetIds}, next?}` with `next` at the top level, `not_found` for an unknown id |
| robustness | no `op` is `bad_request`, an unknown op or an unknown `vendor.` op is `unsupported`, a request over 64 KiB is `bad_request`, malformed JSON is refused; an op that `ops` lists is answered and one it does not list is `unsupported` |
| events | the first call returns ok, no events and a `next`; a later call with it returns ok; a cursor the plugin cannot place yields `catalogChanged` with a current `next`; every event carries the fields of its type |
| load | `load` then `current` agree for first, last, first again (the preset is in effect when `load` returns); unknown id `not_found`, missing id `bad_request`; `unsaved` only from a plugin that reports `modified`; `current.rights`, when reported, agrees with the record (spec 7.1) |
| entitled | neither `packs` nor `ids` is `bad_request`; one `owned`, `not_owned` or `unknown` entry per item asked |
| params, records, exportState (levels 3 and 4) | `params` shape, ranges and roles from the vocabulary; `controls` entries (source, target, amount in -1..1, polarity, `fixed`, `mode: scales`); `audition.kind`; `state.portability`; `exportState` returns RFC 4648 base64 with a `stateKind`, composites carry `parts`, it answers `denied` where the effective `policy.capture` is `deny`, and it does not switch the loaded preset |
| referenceState (level 2) | returns base64 `state` of at most 8192 characters, a `stateKind` and `portability:"reference"`, and does not switch the loaded preset; `plugin.accessibilityProfile`, when given, is 1 |
| protection | for a plugin that offers `entitled` and `load`, `referenceState` or `exportState`: presets of restricted or private rights or `available:false` that `entitled` reports as `not_owned` (by id or by pack) are sampled, up to 5. `load` is refused and never `ok`, and `current` does not change; `referenceState` and `exportState` are refused and return no state; every refusal is `not_entitled` or `not_available` (spec 6.4 order), so `denied` for a preset the user does not own fails (`denied` is for an owned preset whose policy denies capture). No such preset, or no `entitled`, prints a skip line. `--no-load` skips the load probes. A refused load uses no throttle allowance, so `--no-throttle` changes nothing here; it runs before the throttle check |
| state marker (Audio Unit, optional) | reads the state dictionary through `AUAudioUnit.fullState` (v2 and v3). A plugin without the `PresetRelay` key gets a skip line, never a failure. A marker that is there must be an object with `relay` 1, an `id` of 1 to 512 bytes of UTF-8 without NUL that `get` knows, an optional boolean `modified`, an optional `revision` of 1 to 256 characters (a marker without one passes; plugins should not write it), no other key and under 1 KiB (spec E.4); a plugin whose `idStability` is `session` must not write one. After the checker's own loads, when `current` names a preset, the marker's `id` must equal it, and the marker must not vanish. Formats without Audio Unit state (VST3, CLAP) skip it. `dev/testhost/markercheck.cpp` tests this group without a plugin |
| preset name (Audio Unit, a SHOULD) | after the checker's own `load` of the first preset, reads the state dictionary's `name` and `AUAudioUnit.currentPreset.name` and compares each, trimmed of white space, with the preset's record name (spec E.5). Equal prints a PASS line; empty, `Untitled`, missing or different prints a `note` line. A note never fails the run and does not change the exit status. Skipped without Audio Unit state or without a load. `dev/testhost/markercheck.cpp` tests this group without a plugin |
| throttle | `limits.loadsPerMinute` is enforced with `rate_limited` and a positive integer `retryAfterMs`; `not_found` loads do not use the allowance and still answer `not_found` once it is spent (this uses up the allowance, so it runs last; skip with `--no-throttle`) |

`load` replaces the preset in the instance the checker opens, which is its own instance. `--no-load` skips load, current and throttle.
Exit status is 0 when nothing failed, 1 when a check failed and 2 when the plugin could not be opened.

`make clap-test` (part of `make test`, needs `CLAP_INCLUDE`) runs relaycheck on `dev/testplugin/clap`, which has one locked preset, and again with `PRTEST_LEAK=1`, a build that answers `ok` for it and must make relaycheck fail.

## Measured check of `controls` (does the preset do what the routing says?)
`relaycheck` checks the shape of levels 3 and 4. Whether a routing is true for the audio is plugin-specific; two examples render the real
preset and compare: `dev/testhost/controlstest.swift` (Odin 2: mod wheel to filter cutoff, velocity to level, pitch bend range, a control group
with no routing) and `dev/testhost/qscontrols.swift` (QEngine through its AUv3 message channel: mod wheel to filter cutoff, a mod wheel that
scales a pitch LFO, velocity to attack, control group). Lessons from both: free-running LFOs make single takes differ, so take several and
compare distributions; a routing on only some layers is diluted; a routing whose base value is already at its minimum (an attack that is
already instant) cannot be shown, so report it as inconclusive, not failed; fail only when the preset clearly contradicts the claim.
