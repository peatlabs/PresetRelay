# Probe results

Findings from probing installed Audio Unit instruments on macOS. The tool is `probe.swift` (list and one-plugin probe) with `sweep.sh` (all plugins, in-process and out-of-process); raw data is written to `results.jsonl`. Re-run: `swiftc -O probe.swift -o probe && ./probe list > components.txt && ./sweep.sh`.

## Loading and custom properties (212 instrument Audio Units, both load modes)

| Finding | Number |
|---|---|
| Loaded fine out-of-process | 211 of 212 (1 timeout) |
| Loaded fine in-process | 199 of 212 (12 refused to load in-process, 1 timeout) |
| Plugins answering the message channel `presetrelay.v1` before any plugin implemented it | 0 |
| Plugins answering custom AU property ids 64000-64003, in-process | 58: Arturia 54, AIR 3, Plogue 1 (they answer 64000 and 64001) |
| Same, out-of-process | 0: the out-of-process bridge does not pass v2 custom properties through |
| Plugins whose standard AU factory-preset list has more than 1 entry | 24 of 211 (about 11%) |
| ...and that report no list at all | 120 (the rest report exactly 1, a default slot) |

What this means for the spec:
1. Property ids 64000 and above are taken (Arturia, AIR and Plogue use 64000 and 64001). The v2 property uses 1346457454, a large FourCC-derived value.
2. Out-of-process hosting hides v2 custom properties. A host using the v2 property loads the plugin in-process (from a disposable helper process); the v3 message channel and the manifest do not have that limit.
3. A v2 plugin cannot supply `messageChannel(for:)`; it is a method of `AUAudioUnit`.
4. The standard factory-preset list is mostly empty, and where it is large it is mostly generic bank slots (KORG, NI Massive and FM8 and OB-Xd all show exactly 128; VirtualJV shows 4380, which may be real).

## Property id collision check
Property ids 1346457454 to 1346457456: only sforzando "answers", and it answers every id (it also answers 64000 and 64001), so `GetPropertyInfo` success proves nothing. The spec requires a validated `hello`.

## Throwaway plugins
- A v2 AU (`dev/testplugin/PRTestAU.c`, `hosttest.swift`): the in-process set/get round trip works; out-of-process returns -10879 for every property.
- An AUv3 extension (`dev/testplugin/v3/`): the `messageChannel(for:)` round trip works in-process and out-of-process. Out-of-process the v2 property is invalid (-10879).
- So v3 uses the message channel, v2 uses the property (in-process or from a helper).

## Full-library relay check (215 installed instruments, both modes, 430 runs, about 8 minutes)
A plugin counts only if its `hello` reply is a dictionary with an integer `relay` (in-process via the AU property, out-of-process via the message channel). Each plugin runs in its own short-lived process with a 25 s timeout.

| Result | Count |
|---|---|
| Valid relay via property (in-process) | 2: the Odin 2 fork and the v2 test AU |
| Valid relay via message channel (out-of-process) | 1: the v3 test AU |
| False positives | 0 (sforzando and the 54 Arturia / 3 AIR plugins that answer property ids 64000+ do not pass) |
| Refused to load in-process | 12; timeouts: 1 per mode |

The validity rule (a real `hello`, not property-info success) holds on a large real-world library, and no installed plugin implements the relay except the reference ones.

An in-app scan that asks plugins inside the host process is the wrong design: asking about 120 v2 plugins in-process left the application holding about 950 threads, and the scan's own timeout never fired (it hung on plugin 122 of 210 for more than 3 hours). Per-plugin short-lived worker processes are the right one (`host/guide/HOSTING.md`).

## Odin 2 and Surge XT forks
- Odin 2 (v2 AU, JUCE): full `list`, `get`, `load`, `exportState`, `current`, `collections` and `entitled` round trip over the property.
- Surge XT (JUCE 8-era AU wrapper, which needs its own variant of the hook patch, `plugin/sdk/juce/juce8-au-hook.patch`): in-process, `hello`, paged `list` (2,933 patches), `get`, `load`, `exportState` (the fxp file is Surge's state) and `collections` (Favorites). Metadata (category, author, favorite) comes from Surge's own PatchDB. The first call starts the lazy index build, so the count can grow between calls while it indexes.

## Effects (427 installed: 357 `aufx`, 68 `aumf`, 2 `aumi`; both modes, 854 runs, `results-effects.jsonl`)
- Valid PresetRelay answers: 0. No installed effect implements it.
- False positives: 0. No effect answered the property or the channel with a valid `hello`; none answered even the bare property ids, so the property-info quirk is specific to sforzando.
- 426 of 427 loaded out-of-process and 387 in-process (34 runs hung or crashed on the 25 s limit, 7 failed to load).
- The doorway works on an effect: a test effect (`aufx`, `AVAudioUnitEffect`) answers `hello` over the AU property in-process exactly like an instrument.

## Format survey (one Mac, 219 installed instruments)
Every instrument asked through each format's own standard interface, from small throwaway loaders (hand-written interface layouts, results consistent with the formats).
- **Audio Unit** (`AUAudioUnit.factoryPresets`, out of process; 213 answered, 6 timed out): 92 return a list, 13 of those have real names (Dexed 32, Drum8 2 40, FB-7999 64, Fury800 64, Hibernate 128, Miniraze 376, OB-Xd 128 of its 1,019, Rigid Audio Lofi x3, Soundbox 128, Behringer Vintage 100, VirtualJV 4,380). `supportsUserPresets` was false for all. No tags, categories or authors exist in the API.
- **VST3** (`IUnitInfo`; 152 classes from the 173 VST3 twins of those instruments): 57 have program lists, all MIDI program-change placeholders; 94 have no lists; 1 has no `IUnitInfo`.
- **CLAP** (9 bundles; `get_factory` for `clap.preset-discovery-factory/2`, `/draft-2` and the bare id): u-he Zebra2 (4 providers) and ZebraHZ only. Vital, the installed Surge XT 1.1.0 and Surge XT Effects, Soundbox, TX16Wx, FSVR and sforzando: none. A loader on the Surge fork's own CLAP build, which is current source, does return `clap.preset-discovery-factory/2` and `/draft-2`, so the Surge result is about the old installed release.

Conclusion used in the spec (section 1.1): Audio Unit and VST3 carry no preset metadata at all, so the relay is needed there; CLAP can carry it, and most makers still do not implement it. Placeholder rules: `host/guide/HOSTING.md` ("Placeholder preset lists").
