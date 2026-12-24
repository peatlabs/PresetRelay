# PresetRelay specification, version 0.2 (draft)
**Name: PresetRelay.** The AU custom property number 1346457454 is an arbitrary label, not a name; do not read anything into it. The `relay` key in `hello` replies, the message channel (`presetrelay.v1`), discovery paths, header and interface names all use the product name. The VST3 interface id (4.4) is assigned; the CLAP extension id (4.5) is provisional until the CLAP maintainers confirm it (section 13).

License: this specification is dedicated to the public domain (CC0 1.0, `LICENSE-SPEC`); the reference code is Apache-2.0 (`LICENSE`).
Nobody owns it. Fork it freely.

**Conventions.** The key words MUST, MUST NOT, SHOULD, SHOULD NOT and MAY in this document are to be interpreted as described in BCP 14 (RFC 2119 and RFC 8174)
when, and only when, they appear in capitals. Requests and replies are described by `schema/protocol.schema.json`; `test-vectors/` holds fixed examples and a dialogue any implementation can replay (`tools/vectors.py`).

Anything marked **VERIFY** has not been tested yet. Section 11 and `STATUS.md` say what has been tested. Appendix C points to the change history.

## The core in one page

A plugin answers small JSON requests about its own presets. That is all. Everything not in this summary is optional. The rest of this document is the full draft; section numbers below point into it.

**One function** per plugin: request in, reply out. The same function serves every plugin format.
Request `{"op":"...","v":1,...}`. Reply `{"ok":true,...}` or `{"ok":false,"error":{"code":"...","message":"...","retryAfterMs":N}}`.

### Level 1: catalog (names and data; nothing is loaded)
| op | request | reply |
|---|---|---|
| `hello` | | `relay:1` (an integer; this is how a host knows you take part), `plugin:{name,id}`, `access`, `ops:[...]`, `revision`; optional `counts:{presets}` and `limits` |
| `list` | `cursor?`, `limit?`, `fields?` | `presets:[record]`, `next?` (opaque cursor; absent on the last page), `revision` (required; equals `hello.revision`) |
| `get` | `id` | `preset: record` |
| `collections`, `collection` | optional | list them in `ops` only if you offer collections; otherwise answer `unsupported` (5.3) |

A **record** needs only `id` and `name`. Add what you have (`categories`, `tags`, `pack`, `creator`, `description`, `fields`, and more; 5.2).
`id`: UTF-8, 1 to 512 bytes, no control characters (NUL included), stable for the scope `idStability` declares (by default across launches, updates and machines). A plugin SHOULD leave out of `list` a preset that cannot play on this machine (5.2.1).
`revision`: a string that changes whenever anything `list`, `get`, `collections`, `collection` or `hello.packs` returns changes (6.5). While the catalog is still being built, send `building:true` in `hello` with a different `revision`, and answer `busy` to everything except `hello` and `events`; when done, leave `building` out. A host polls `hello` on the same instance.
Cursors are opaque strings you issue. A cursor you did not issue, or one for an older `revision`, is `bad_request` (6.5). `limit` below 1 or not an integer is `bad_request`; above `limits.pageMax` it is clamped.

### Level 2: audition (a host may ask you to load a preset)
| op | request | reply |
|---|---|---|
| `load` | `id`, `discardEdits?`, `async?`, `reveal?` | `ok` once the preset is in effect; or an error. A plugin that reports `modified` MAY refuse with `unsaved` if the load would discard the user's edits |
| `current` | | `id?`, `modified` |
| `events` | `since?` | `events:[...]`, `next` (required; pull model; an unknown `since` gives one `catalogChanged` event, 6.6) |
| `entitled` | `packs?` or `ids?` (one of them is required) | `entitled:{item: owned\|not_owned\|unknown}`, one entry per item (answered locally) |

A plugin MAY say how often loads are allowed (`limits.loadsPerMinute`; 0 or absent means no limit) and then answers `rate_limited` with `retryAfterMs` (required) beyond it. A refused or `busy` request does not use allowance (3.2). The check order is in 6.4.

### Levels 3 and 4: more, only if you choose
Level 3 adds `params`, per-record `controls` and `audition` hints (5.5, 5.6). Level 4 adds `exportState` (6.1). `hello.access` says which level you chose. `ops` is authoritative and a plugin MAY leave out any op of its level (3.1). Ops above the level, and ops not in `ops`, answer `unsupported`.

Optional and draft: a plugin may also record the loaded preset's catalog id in its Audio Unit saved state (spec Appendix E.4); it costs nothing at level 1.
A plugin SHOULD also report the loaded preset's name through the format's ordinary current-preset mechanism (Audio Unit `PresentPreset` and the state `name`, `currentPreset` in v3; spec Appendix E.5); display text only, at most 128 bytes.

### Errors
`unsupported`, `not_found`, `busy`, `rate_limited`, `bad_request`, `not_available`, `not_entitled`, `needs_authorization`, `unsaved`, `denied`, `failed` (appendix B).

### How the request reaches your function
One doorway per plugin format (section 4): a `manifest.json` file for level 1 with no plugin code (4.1), the Audio Unit v3 message channel `presetrelay.v1` (4.2), the Audio Unit v2 custom property `1346457454` (4.3), a VST3 interface on the edit controller (4.4), or the CLAP extension `presetrelay/1` (4.5).

### Rules that matter
Never block the audio thread. Answer within `limits.timeoutMs` (at most 60 s; hosts assume 30 s when absent). Treat every request as untrusted: at most 64 KiB in and 16 MiB out (`bad_request`, `failed`), unknown request keys ignored, nothing throws across the doorway. Rights are courtesy labels, not protection (3.1, 7).

### Do it
No code: a CSV and `tools/manifest.py` (`plugin/guide/IMPLEMENTING.md` 2a). Live: copy one helper file (Swift `PRCatalog`, C++ `presetrelay::Catalog` or the plain C API) and give it your presets and a `load` callback. Then run `build/relaycheck <your plugin>`. For any other language or platform, `schema/protocol.schema.json` describes every message and `python3 tools/vectors.py replay <your program>` replays a fixed dialogue (`test-vectors/`).

## 1. What it is

A **data relay**: an optional way for a plugin to tell a host about its own contents (presets, categories, tags, collections, settings and how its controls are wired) and to load one of its own presets on request, without the host scraping disks, reading vendor databases or automating the plugin's UI.

- The plugin chooses whether to take part and how much to share (section 3).
- The host chooses whether to use it and what to do with the data. The relay never decides that. It has no screens and no behavior of its own.
- It is **type-agnostic**: instruments, effects, MIDI processors and anything else that has presets or settings (section 5.5).
- It is **format-agnostic**: one core (a JSON request in, a JSON reply out) with a thin doorway per plugin format (section 4).

This is a starting point, not a finished standard. Better designs are welcome, and this document may be used as raw material.

### 1.1 What each plugin format already gives a host
Audio Unit and VST3 carry no preset metadata. CLAP preset-discovery already carries names, tags, creators, descriptions and loading, so a CLAP plugin that implements it needs nothing from this specification for those. A host SHOULD read CLAP preset-discovery itself (6.3) and use the relay extension only for the rest. The relay adds rights, live loading and parameters on top of CLAP preset discovery, and the CLAP doorway stays. The format table and the measurements are in `docs/BACKGROUND.md`.

## 2. Principles
A plugin that does not implement the relay behaves exactly as before, and a host that does not know it never sees it. The plugin stays in charge of what it exposes. Nothing is required of a host. Rights and policy flags are advisory labels, not copy protection (3.4, 7). The relay is never an easier bulk path than doing it by hand (3.2). The ten principles are listed in `docs/BACKGROUND.md`.

## 3. How much a plugin shares, how it is found, and what it allows

### 3.1 Access levels

A plugin declares one level in `hello` (`"access"`). `access` is the highest level the plugin shares; `ops` is authoritative. Hosts MUST check per operation (`ops`), not per level, and MUST NOT call an op that `ops` does not list. A plugin MAY leave out of `ops` any op of its level (for example `collections` when it has none, or `referenceState`); it answers `unsupported` to an op it does not list and MUST NOT answer `ok:true` to one. A host that does not know an `access` value treats it as `catalog` and relies on `ops`.

| Level | Name | Operations | What a host can learn |
|---|---|---|---|
| 1 | **Catalog** | `hello`, `list`, `get`; optionally `collections`, `collection` | names, categories, tags, creators, packs, collections, rights and policy flags. Nothing that carries a preset's content. Throttling none needed. |
| 2 | **Audition** | + `load`, `current`, `entitled`, `events`, `referenceState` | the host can have the plugin load one preset at a time. Throttling is enforced by the plugin (3.2). No full state export (`referenceState` gives only a pointer). |
| 3 | **Insight** | + `params`, per-preset `controls`, `audition` hints | how the plugin's controls are named and wired, and how each preset is routed. Throttling as level 2. |
| 4 | **Open** | + `exportState` | everything, including the preset's saved state without audible switching. No throttling required. |

Two further rules:
- A plugin may mark a single preset `"capture": "deny"` (3.4) to keep it out of `exportState` even at level 4; the plugin then answers `denied`. `capture: deny` does not govern `referenceState`, which carries no preset content (E.1). A plugin that wants to withhold even that pointer answers `referenceState` with `denied`. A host treats `denied` as final for that request: no retry, no other route through the relay.
- Honest limit: once a plugin supports `load`, an in-process host can read the plugin's saved state through the format's own API (for an Audio Unit, `fullState`). The levels control what the *relay* gives out, not what the format allows.

### 3.2 Throttling and refusal (enforced by the plugin)

Every request goes through the plugin's own handler, so the plugin can enforce limits and a host cannot skip them.

- `hello.limits` MAY carry: `pageMax` (default 500), `timeoutMs` (at most 60000; a host uses 30000 when it is absent), `loadsPerMinute` (default recommended 10 at level 2 and 3; 0 or absent
  means no limit).
- Over the limit, the plugin answers `{ok:false, error:{code:"rate_limited", retryAfterMs:N}}`. `retryAfterMs` is REQUIRED (a positive integer, milliseconds). A host MUST wait at least `retryAfterMs`, or at least 60000 ms when it is missing or is not a positive integer, treats a value above 600000 as 600000, MUST NOT retry in a loop, and treats repeated refusals as "stop".
- Only a load that happened uses allowance. A `load`, or a `referenceState` that gets as far as asking the plugin for the state, takes one unit from the one allowance they share. Requests refused before the plugin is asked (`unsupported`, `bad_request`, `not_found`, `needs_authorization`, `unsaved`, `rate_limited`) take none. A unit taken for the call is given back when the plugin answers `busy`, `not_found`, `not_available`, `not_entitled`, `needs_authorization` or `denied` (check order: 6.4).
- A plugin MAY refuse `load` of any preset the user does not own (`not_entitled`) or that is not available (`not_available`).

### 3.3 Discovery without loading the plugin

A host should not have to load every plugin to learn who takes part (loading triggers licence checks, activation prompts and crashes). A plugin therefore advertises itself statically:

- **Discovery file** (all formats, all platforms): `PresetRelay/discovery.json` inside the plugin's bundle resources (`Contents/Resources/` on
  macOS; the bundle folder for VST3 on Windows/Linux). For single-file plugins that have no resources (CLAP `.clap` files on Windows and Linux), a
  sidecar file `<plugin file>.presetrelay.json` next to the plugin.
  ```
  { "relay": 1, "access": "catalog | audition | insight | open",
    "kind": "instrument | effect | midi-effect | other",
    "manifest": "optional file name of a level-1 manifest, inside the same PresetRelay folder (default manifest.json)",
    "startupMs": "optional integer 0 to 600000, typical time to instantiate the plugin, in milliseconds" }
  ```
  `startupMs` is a hint for plugins that take long to start. A host gives such a plugin a start limit of at least twice that value (`host/guide/HOSTING.md`). The same key is allowed in `plugin` (5.1).
- **macOS shortcut:** the same object under the key `PresetRelay` in the bundle's `Info.plist` (hosts already parse it). For an AUv3, in the
  extension's `Info.plist`.
- **CLAP:** a feature string `presetrelay` in the plugin descriptor's `features`. **VERIFY**: whether hosts keep unknown features.
- A host that finds none of these does not load that plugin to ask, unless the user turned on scanning or asked for that plugin to be checked. The native adapters of 6.3 need a loaded plugin, so the same rule applies to them.
- The discovery file is a hint, not proof: a host still validates `hello` (section 4.3, point 2).

### 3.4 Policy (advisory)

An optional plugin-wide `policy`, overridable per preset (same keys), says what the maker is comfortable with. It is advisory in the same way
rights flags are: honoured by well-behaved hosts, not enforceable.

```
"policy": { "analysis": "allow | ask | deny",   // host analysing the preset (rendering, measuring, indexing its content)
            "ai":       "allow | ask | deny",   // showing this plugin's data or presets to AI services or AI features
            "training": "deny",                 // using it to train models ("allow" is also legal, but "deny" is the expected use)
            "capture":  "allow | deny",         // capturing the preset's state out of the plugin
            "share":    "allow | ask | deny",   // passing patches made from it to other people
            "render":   "allow | ask | deny" }  // audio rendered from it that leaves the user's machine (published demos, shared previews, files handed to others); a host's own local previews and measurements are `analysis`
```
Absent keys mean unspecified (the host neither assumes permission nor refusal and may ask the user), except where section 7.2 gives
protective defaults for `restricted` and `private` content.

**Scope.** A key can be given for the whole plugin (`hello.policy`), for a pack (`hello.packs[].policy`, 7) or for one preset (`policy` on the record). Rights and policy resolve per key: for each key the narrowest scope that states it wins, in the order preset, pack, plugin. A preset's pack is `rights.pack` when the record has it, otherwise `pack.id`; when the two differ, `rights.pack` wins.

## 4. Doorways

All doorways carry the same request and reply content (section 6). A plugin implements one function and a thin shim per format:
`std::string handleRequest(const std::string& requestJson)` in the C++ reference. Each doorway is called off the audio thread.

### 4.1 Manifest file (no plugin code)
Host looks, in order, for `manifest.json` in:
1. `<plugin bundle>/Contents/Resources/PresetRelay/`
2. `/Library/Application Support/PresetRelay/<bundle id>/` (an installer or a third party may place one)
3. `~/Library/Application Support/PresetRelay/<bundle id>/`

(The file names are the same on Windows and Linux. The folders to search there are open, section 13.) A manifest found under Application Support is matched to a plugin by its folder name, which is the plugin's bundle identifier, or by `plugin.identity.au` equal to the plugin's Audio Unit type, subtype and manufacturer. `plugin.id` is a free string and is not used for matching. The manifest is a catalog document (section 5) validated by `schema/manifest.schema.json`. It is level 1 only: there is no live plugin to answer `load`. A manifest in Application Support is a claim by whoever placed it. A host treats its `rights` and `policy` as the plugin's claim for that plugin, not as proof, and a plugin's own answers win.
`plugin/guide/manifest.example.json` is the smallest useful one.

### 4.2 Audio Unit v3 (`AUAudioUnit`)
`AUAudioUnit.messageChannel(for: "presetrelay.v1")` (macOS 13+). The object returned implements `callAudioUnit(_:)`: request dictionary in,
reply dictionary out; nil if unsupported. Allowed value types are NSArray, NSDictionary, NSOrderedSet, NSSet, NSString, NSData, NSNull, NSNumber,
NSDate, which covers everything here. A v3 unit does not expose the 4.3 property. **VERIFY**: not yet tested with a shipping third-party AUv3 plugin.

### 4.3 Audio Unit v2
Custom property id **1346457454** (an arbitrary number). Property ids in the 64000 range are not safe: Arturia, AIR and Plogue already use 64000 and 64001. The value is a `CFPropertyList` dictionary. Protocol: `AudioUnitSetProperty` with a request dictionary, then `AudioUnitGetProperty` to read the reply. A Get with no preceding Set returns the reply to `hello`. The pair is per instance and not atomic: one request at a time per instance.

Constraints:
1. **In-process only.** Out-of-process (Apple's bridge), a v2 plugin gives `-10879` for the property even if it implements it. A host asks from a disposable helper process per plugin, never from the main application process. The rule is about loading a plugin only to ask it. A host may send `hello`, `current` and `events` to an instance the user has already loaded in the host itself, with a short timeout, and treats an error as unknown.
2. **Never trust `GetPropertyInfo` success.** A doorway is present only if a `hello` reply is a dictionary with an integer `relay`.
3. **A v2 plugin cannot implement `messageChannel(for:)`** (that is on `AUAudioUnit`).
4. **Frameworks need a hook.** JUCE has no extension point for custom AU properties. `plugin/sdk/juce/` has a patch (`plugin/guide/IMPLEMENTING.md` 8.2).
5. **Give the plugin a live main run loop.** A handler may hop to the main thread and wait for it. A host process MUST run `RunLoop.main.run()` (or an `NSApplication` loop) on the main thread and execute requests on the main thread. `dispatchMain()` deadlocks.

### 4.4 VST3
A plugin implements a custom interface found with `FUnknown::queryInterface` on its **`IEditController`**. (`IMessage` does not fit: it is for the plugin's own component and controller.)
```
class IPresetRelay : public Steinberg::FUnknown {   // IID: 0x7d3b9921, 0xa409477c, 0xbbb28829, 0x60c819d2
    virtual Steinberg::tresult PLUGIN_API request (const char* requestJson, Steinberg::int32 requestSize, Steinberg::IBStream* reply) = 0;
};
```
A host calls `queryInterface` on the controller with that IID, after connecting component and controller as hosts do. The request is UTF-8 JSON (at most 64 KiB, 6.4). The JSON reply is written to `reply`. `request` returns `kResultOk` whenever a reply was written (it may itself be `{"ok":false,...}`). Requests are serialised, one at a time per plugin. In-process only.
If the plugin also provides `IUnitInfo` program lists, hosts SHOULD read those first and treat this as the richer layer, but only when the list is real (6.3).
`plugin/sdk/vst3/PresetRelay_VST3.h` is a header-only implementation (it needs the VST3 SDK headers) that wraps the same `Handler` used for every other format. With JUCE 7 or later no JUCE patch is needed (`plugin/guide/IMPLEMENTING.md` 8.2).

### 4.5 CLAP
**Use CLAP's own mechanisms first.** A plugin that implements `preset-discovery` and `preset-load` already tells a host its presets' names, tags, creators and descriptions and can load one. Implement the extension below only for what CLAP lacks: collections, rights and `entitled`, `params` roles, per-preset `controls`, `audition` hints, `events`, `policy` and `exportState`. A host reads both (6.3). The relay adds rights, live loading and parameters on top of CLAP preset discovery, and the CLAP doorway stays. Field names match preset-discovery, so one data set can feed both.
**Loading.** A host loads a preset it found through preset-discovery with CLAP's own `preset-load`. It uses this extension's `load` for ids the relay listed. A plugin that has both SHOULD make the two agree (the relay `load` may call the same code) and may state the native location in the record's `location` so a host can merge the two lists. The relay `load` adds what `preset-load` lacks: `unsaved`, `rate_limited`, `not_entitled`, `not_available` and `async`.
A CLAP plugin returns an extension from `clap_plugin_t::get_extension("presetrelay/1")` pointing at:
```
typedef struct clap_plugin_preset_relay { bool (*request)(const clap_plugin_t *plugin, const char *request_json, uint32_t request_size, const clap_ostream_t *reply); } clap_plugin_preset_relay_t;
```
`request` takes the UTF-8 JSON request (at most 64 KiB) and writes the JSON reply to `reply`. It returns true when a reply was written (it may itself be `{"ok":false,...}`), on the main thread, one request at a time. A plugin lists the descriptor feature `"presetrelay"` so a host can find it without loading it (3.3). `plugin/sdk/clap/preset_relay.h` is the header.

### 4.6 Other formats
LV2, AAX, standalone and anything else: not specified here. The core is one function, so a shim is small; anyone can add one and should say so in the repo.

## 5. Data model

All content is JSON (UTF-8). In the dictionary doorways the same structure uses native types (a JSON `true` may arrive as 1; hosts treat the two alike).
Every object may contain extra keys; unknown keys are ignored. The state marker (E.4) is the one closed object: it has no other keys. Vendor keys use a prefix: `vendor.<name>.<key>`.

### 5.1 Plugin description (in `hello` and in a manifest)
```
"plugin": { "name": "...", "id": "...", "version": "...",
            "kind": "instrument | effect | midi-effect | other",
            "identity": { "au": {"type":"aumu|aufx|aumf|aumi", "subtype":"...", "manufacturer":"..."},
                          "vst3": {"classId":"..."}, "clap": {"id":"..."} } }
```
`identity` names the plugin in each format so a host can open the right one from a stored catalog; give whichever apply. `plugin.startupMs` is optional: an integer from 0 to 600000, the typical time to instantiate the plugin in milliseconds (3.3).

### 5.2 Preset record
```
{
  "id":          "string, required. Stable across plugin versions and machines; unique within this plugin.",
  "name":        "string, required",
  "available":   true,                  // false if its content isn't installed here (5.2.1)
  "kind":        "single | composite",   // composite = built from other presets (multi, performance, combination, mix, kit); default single (5.2.2)
  "uses":        ["ids of the presets a composite is built from"],
  "state":       { "portability": "self-contained | reference | requires-content", "requires": [ { "kind": "file | pack | plugin | hardware", "name": "...", "hash": "optional" } ] },   // 5.2.3
  "creator":     "string",
  "description": "string, plain language; hosts may index it",
  "pack":        { "id": "string", "name": "string", "version": "string" },
  "bank":        "string",
  "origin":      "factory | pack | user | cloud",
  "tags":        ["strings, free-form"],
  "categories":  [["Bass","Sub"], ["Reverb","Hall"]],   // each item is a path, root first
  "fields":      { "genre": ["Dubstep"], "character": ["Warm","Dark"], "vendor.acme.era": "1983" },   // see 5.4
  "favorite":    false,
  "rating":      0,                      // 0-5, the user's, if the plugin keeps one
  "notes":       "string, the user's own note",
  "created":     "ISO-8601", "modified": "ISO-8601",
  "location":    { "kind": "file | db | internal", "uri": "optional: a path RELATIVE to your content folder, never absolute (section 8)" },
  "rights":      { ... },                // section 7
  "policy":      { ... },                // section 3.4, overrides the plugin-wide policy
  "audition":    { ... },                // section 5.5, level 3
  "controls":    [ { ... } ],            // section 5.6, level 3
  "related":     [ { "id": "...", "relation": "variation | init | companion | similar" } ],   // 5.2.4
  "preview":     { "audio": "https URL of a demo clip the maker already ships" },               // 5.2.4
  "program":     { "msb": 0, "lsb": 0, "pc": 12 }   // MIDI bank select and program change that select this preset (5.2.4)
}
```
Only `id` and `name` are required. **Ids** are UTF-8 strings of 1 to **512 bytes (a MUST)** that contain no control character (C0, DEL and C1, so no NUL either). A plugin SHOULD also keep line and paragraph separators, bidirectional controls and invisible characters out of ids, because a host refuses a record whose id has one (section 8). The same limits apply to collection ids, pack ids and every id in a request. A host drops a record whose id breaks the rule; a plugin answers a request whose id breaks it with `bad_request`. Ids MUST be stable for the scope that `idStability` declares (6): by default across launches, updates and machines. A path-like form is recommended, not required.

**Records in `list` and in `get`.** A record in `list` MAY omit optional keys that `get` returns (for example `controls`, which is large). A key present in both MUST have the same value. `get` returns the full record.

#### 5.2.1 Availability
`available:false` means the content is not on this machine. **A plugin SHOULD leave out of `list` any preset it cannot play correctly here** (for example a user preset that needs a preset card the user has not installed). List an unavailable preset only if the user would want to see it and be told (a store-style catalog); then mark it `available:false` and refuse `load` with `not_available`. A preset that would play with a missing part is treated the same way. Ownership (`entitled`) and availability are separate.

A record with `available:false` MAY carry `unavailableReason`, a short string of at most 200 characters for the user (for example "volume offline" or "library not installed"). It is allowed only with `available:false`, is for display and never for logic, and carries no path, licence key or account name. A host still lists the preset, shows it as unavailable with the reason (sanitized like any other plugin text), and does not offer it for loading. When the content lives on a volume that is offline, a plugin keeps listing its presets as `available:false` with a reason instead of dropping them or accepting `load` and failing late; `load` answers `not_available`.

#### 5.2.2 Composite presets
Many plugins have presets built from other presets: multis, performances, mixes, combinations, kits. Mark them `kind:"composite"` and list the ids they use in `uses`
(`related` is for loose links). A composite's `exportState` may return the parts' states in `parts` (section 6). `current` reports the composite's own id, never a part's; the parts are listed in `uses` of the record `get` returns. A host that does not understand composites sees an
ordinary preset.

#### 5.2.3 What a captured state contains (`state`)
Capturing by `load` then the host's own state API (6.1) can yield a state that only *points at* content (a card name, a file path, a sample set). State it per record so a host knows whether the saved patch will work on another machine: `self-contained` (everything is in the state), `reference` (the state names content that must be present: `requires` lists it), `requires-content` (self-contained settings that still need installed content to make sound). Absent means unknown. `requires.hash` lets a host check it holds the same content. `requires.kind` is `file`, `pack`, `plugin` or `hardware`; for `hardware`, `name` names the device the preset needs. A preset that still loads in a reduced mode without the device stays `available:true`; a host labels the requirement and does not hide the preset.

#### 5.2.4 Related presets, previews, MIDI program numbers
- `related`: links to other records, each with a `relation` of `variation`, `init`, `companion` or `similar`. The maker knows these; a host cannot infer them.
- `preview.audio`: an `https` URL of a demo clip the maker already ships. A file inside the plugin's bundle is not accepted. A host plays it only when the user asks, never fetches it on its own, and applies the link rules of section 8.
- `program`: the MIDI bank select (`msb`, `lsb`) and program change (`pc`) that select this preset, for plugins that follow MIDI program numbers. A host that only sends MIDI can select the preset with these.

### 5.3 Collections
```
{ "id": "...", "name": "...", "kind": "factory | user | smart", "presetIds": ["..."], "description": "...", "modified": "ISO-8601" }
```
`collections` and `collection` are optional ops (3.1). A `collections` reply carries no `presetIds`; a host that needs membership asks `collection` for that id. The `collection` reply is `{ "collection": { "id", "name", ..., "presetIds": [one page] }, "next"? }` with `next` at the top level of the reply, not inside `collection`. It is paged by `cursor` under the rules of 6.5; a plugin that does not page returns every id and no `next`.

### 5.4 Fields
`hello` (or the manifest) may include `fieldDefs` so a host can label fields it has never seen:
`{ "key": "genre", "label": "Genre", "type": "string[] | string | number | bool | enum", "values": ["..."], "wellKnown": true }`.
Values are strings or arrays of strings (a host turns scalars into text and ignores nested objects). Well-known keys: `genre`, `character`,
`timbre`, `style`, `mood`, `era`, `author`, `soundpack`, **`instrument`** (what the sound source is, for instruments) and **`effect`** (what the
processing is, for effects: reverb, delay, compressor...). Use the ones that apply to your plugin's kind.
`type:"string"` means one value per preset, `type:"string[]"` means several. For a flat facet, `values` is in display order. A hierarchy belongs in `categories` (ordered paths), not in `fieldDefs`. A host that does not understand a facet MAY turn each value into a plain tag (optionally as `key: value`).

### 5.5 Audition hints (level 3, type-neutral)
How to hear a preset properly, which depends on what kind of plugin it is. Every key is optional; omit what doesn't apply.
```
"audition": {
  "kind":  "keyed | drums | keyswitch | sequence | arranger | pad | oneshot | insert | send | generator",
  // played sources (instruments, MIDI processors):
  "notes": [48,55,60], "range": [36,84], "velocity": [40,100], "keyswitches": [24], "monophonic": false,
  // processors (effects):
  "input": "drums | bass | guitar | vocal | keys | full-mix | noise | any",   // what kind of signal to feed it
  "needsSidechain": false, "inputLevelDb": -18,
  // both:
  "tempoSync": true, "tailSeconds": 6, "loadMs": 1200, "memoryMB": 800 }
```
`arranger` means the plugin plays patterns from the chords it is given, so a host holds a chord. State `range` for solo instruments that sound only in their real range. `loadMs` is the time before a sample streamer's notes are audible. The reasons are in `plugin/guide/IMPLEMENTING.md` 8.2.

### 5.6 Controller routing, `controls` (level 3)
How *this* preset responds to performance and signal controls, so a host can answer "does the mod wheel open the filter?" by lookup.
```
"controls": [ { "source": "modwheel | aftertouch | velocity | pitchbend | expression | sustain | sidechain | input.level | tempo | macro.N | lfo.N | env.N",
                "target": "filter.cutoff | amp.level | osc.pitch | fx.reverb.mix | ... | a parameter id",
                "amount": 0.6, "polarity": "up | down | bipolar" } ]
```
`target` uses the same role vocabulary as `params` (6). `amount` is the share of the target's range moved by the source at full travel (-1 to 1; omit when unknown). **Absent `controls` means unknown, not none; an empty list means no routings.** Hosts should not trust the list over what they hear.
Put `controls` in `get`, not `list`. Sources may be named by the plugin (for example `env.filter`) and roles carry instance numbers (`filter.2.cutoff`). Two optional flags make the list complete. `"fixed": true` marks a routing built into the instrument rather than drawn by the preset author (velocity to amp level, key tracking, pitch bend range). `"mode": "scales"` with `"scales": "<source>"` marks a source that scales another source's effect on the target instead of moving it (mod wheel scaling an oscillator's modulation of the filter).

## 6. Operations

Requests are `{ "op": "<name>", "v": 1, ...args }`. Replies are `{ "ok": true, ... }` or `{ "ok": false, "error": { "code": "...", "message": "...", "retryAfterMs": N } }`.
Error codes: `unsupported`, `not_found`, `busy`, `rate_limited`, `denied`, `bad_request`, `not_available`, `not_entitled`, `needs_authorization`, `unsaved`, `failed` (Appendix B).
Operations named `vendor.<name>.<op>` are legal extensions (10); a plugin that does not know one answers `unsupported`.

| op | level | args | returns |
|---|---|---|---|
| `hello` | 1 | `host:{name,version}` | `relay:1`, `plugin` (5.1), `access`, `ops:[...]`, `revision`, `counts:{presets}` (the number of records `list` returns over all pages), `fieldDefs`, `limits`, `policy`, `packs`, `building`, `idStability`, optional `authorization` (6.9); `plugin.accessibilityProfile:1` when the plugin follows the accessibility profile (Appendix E.3) |
| `list` | 1 | `cursor`, `limit`, `fields:[names]` | `presets:[...]`, `next` (absent on the last page), `revision` (REQUIRED, equal to `hello.revision` at that moment). Rules for `cursor`, `limit` and `fields`: 6.4 and 6.5 |
| `get` | 1 | `id` | `preset`: the full record |
| `collections` | 1, optional | `cursor`, `limit` | `collections:[...]` without `presetIds`, `next` |
| `collection` | 1, optional | `id`, `cursor` | `collection` with `presetIds` (one page), `next` at the top level of the reply (5.3) |
| `load` | 2 | `id`, optional `reveal` | `ok`; the plugin loads the preset itself, without the audio thread, in the instance asked. `reveal:true` also shows it in the plugin's own window (a plugin that cannot ignores it). Optional `discardEdits:true` (default false): a plugin that reports `modified` MAY refuse a `load` that would throw away edits with `unsaved` unless it is set. Optional `async:true`: see below. Or `busy` / `rate_limited` / `not_entitled` / `not_available` / `needs_authorization` / `unsaved`. Check order: 6.4 |
| `current` | 2 | none | `id` if known (for a composite, its own id, 5.2.2), `modified:bool` (true when loading another preset into this instance would discard the user's unsaved edits), optional `authorization` (6.9), optional `rights` (section 7) of the preset loaded right now, **including one the user picked in the plugin's own browser** (omit when unspecified; keep reporting it after edits). A plugin with restricted or private content SHOULD implement `current` with `rights` (7.1). `modified` absent: a host assumes true. `id` absent: unknown, or not in the catalog. Only a plugin that reports `modified` produces `unsaved` |
| `entitled` | 2 | `packs:[ids]` or `ids:[preset ids]` (at least one of the two; neither is `bad_request`) | map of item to `owned | not_owned | unknown`, one entry per distinct item asked. Unrestricted presets answer `owned`, unknown ids `unknown`. Local answer only |
| `events` | 2 | `since` (opaque cursor, omit the first time) | `events:[...]`, `next` (REQUIRED). Event types: 6.6. A pull model that works the same in every doorway; push is optional |
| `referenceState` | 2 | `id` | `state` (base64, at most 8192 characters, so at most 6144 decoded bytes), `stateKind` (6.7), `portability:"reference"`, optional `requires` (5.2.3). A small state that makes the plugin load that preset from its own library when restored; it never carries the program, samples or anything decrypted (E.1). Same errors as `load`; it does not change the loaded preset |
| `params` | 3 | none | `parameters:[{id, name, role, section, unit, min, max, default, step}]`, `macros:[ids]` (see roles below) |
| `exportState` | 4 | `id` | `state` (base64 of the plugin's state bytes), `stateKind` (free string, 6.7), optional `portability` and `requires` (as 5.2.3), optional `parts:[{id,state,stateKind}]` for a composite |

**Instances.** A host SHOULD audition in an instance of its own, never in the instance on the user's track.
**Asynchronous load.** A plugin whose loads can take long declares `limits.loadMode:"async"` in `hello`. A request with `async:true` is then answered at once with `{ok:true,pending:true}`, and the result arrives as a pull event: `{type:"loaded",id}` or `{type:"loadFailed",id,error}`; `current` also reports the id once it has taken effect. A plugin that does not declare `async` ignores the flag and loads synchronously (`load` returns after the change has taken effect, within `limits.timeoutMs`). A host never assumes a preset is playable before `loaded` or a synchronous `ok`.
**Authorization.** A plugin that needs the user to sign in or activate it answers `needs_authorization`; see 6.9.
**Id stability.** `hello` may declare `idStability`: `permanent` (ids survive updates, reinstalls and other machines; the default if absent), `per-install` (stable on this machine only) or `session` (valid until the plugin
restarts). Hosts MUST NOT store `session` ids and SHOULD say so when they store `per-install` ones.
**Timeouts.** `limits.timeoutMs` (at most 60000; 30000 when absent): a host gives up after that and treats the plugin as not answering.
**Roles** for `params` and `controls` targets (starter vocabulary; extend with `vendor.*`): `filter.cutoff`, `filter.resonance`, `filter.type`, `env.amp.attack|decay|sustain|release`,
`env.filter.*`, `osc.pitch`, `osc.detune`, `osc.shape`, `amp.level`, `pan`, `fx.reverb.mix|size|decay`, `fx.delay.time|feedback|mix`, `comp.threshold|ratio|attack|release|makeup`,
`eq.band.N.freq|gain|q`, `drive`, `mix`, `output.level`, `macro.N`, `lfo.N.rate|depth`, `pitch`, and the performance controls `performance.modwheel|pitchbend|aftertouch|expression|sustain`. A destination or parameter with no shared name uses `vendor.<name>.<what>` (for example `vendor.qs.sample_start`); never invent an unprefixed role. A role is optional on any parameter.

### 6.1 Capturing a preset into the host's own library
1. **`load`, then read the host's own state API** (recommended). For an Audio Unit, `load` then `AUAudioUnit.fullState`.
2. **`exportState`** (level 4): the state bytes without audible switching. A host that does not recognise the `stateKind` MUST NOT guess; it falls back to route 1.
A synchronous `load` MUST take effect before it returns (or return `busy`); an `async` load answers `pending` first (6). A host does not rely on that: after `load` it polls `current` (every 100 ms for up to about 2 seconds) until `current.id` equals the id it loaded, and only then reads state. A host without `current` treats the load as unverified. Some plugins fill their native preset lists or report their real state only after audio resources exist; a host allocates them before it reads.

### 6.2 Using it from a host: three ways, all optional
1. **Not at all.** The host keeps doing what it does.
2. **For information only.** Lists, tags, categories, packs and collections feed the host's own search and details; the host keeps loading presets its own way.
3. **For everything, including opening a preset.** The host opens the plugin as it always does (`identity` says which one), asks it to `load` that id (`reveal:true` also shows it in the plugin's window), then saves the result in its own format as usual. From then on the session or preset file does not depend on the relay.
A host can mix these per plugin.

### 6.3 Adapters: native sources, one schema
A host SHOULD normalise what a plugin format already says (CLAP preset-discovery, VST3 `IUnitInfo` programs and `.vstpreset` info, Audio Unit `factoryPresets`) into the record shape of 5.2, so its own code handles one schema. The source label it adds is the host's own and is never sent on the wire. A native list is used only when it is real. A list is a **placeholder**, and the host ignores it, when its first 32 names number fewer than 2, or 90% of them are generic (empty, digits only, `Untitled`, `Default`, `Init`, `<disabled>`, `Prog N`, `Program N`, `Preset N`, `Set List Slot N`, `ProgramChange N`, MIDI descriptions), or 90% are the same string. A relay-speaking plugin overrides native lists. An adapter prefixes the ids it makes with their source (for example `native/clap/...`, `native/vst3/...`, `native/au/...`) so they cannot collide with a plugin's own ids. The adapters are part of the host, not the plugin. The field mapping, the exact patterns and the measurements are in `host/guide/HOSTING.md` (section 8 and "Placeholder preset lists").

### 6.4 Validation, limits and check order
Every doorway reaches the same request function, and these rules are enforced inside it, so no doorway can skip them.
1. **Size.** A request is at most 64 KiB of UTF-8 JSON; a reply is at most 16 MiB. A larger request is answered `bad_request`; a reply that would exceed the cap is replaced by `failed`.
2. **Malformed requests are `bad_request`:** not a JSON object; an object that repeats a key at its top level (parsers disagree on which copy counts); `op` missing or not a string; a required argument missing or of the wrong type; an `id` that is empty, longer than 512 bytes or contains a control character (5.2); `limit` that is not an integer of at least 1; a `cursor` that is not a string; `entitled` with neither `packs` nor `ids`.
3. **Unknown things are ignored or refused, never fatal.** A plugin ignores request keys it does not know. `v` is informational in major version 1: hosts SHOULD send `v:1` on every request; a plugin MUST NOT require it and MUST NOT fail on a higher value. An unknown `op` is `unsupported`.
4. **`limit`.** Absent: the plugin picks a page size of at most `limits.pageMax` (default 500; `pageMax` is the plugin's own setting, not a constant). Above `pageMax`: clamped to it. Below 1 or not an integer: `bad_request`.
5. **`fields`.** A hint naming top-level record keys the host wants in `list`. A plugin MAY ignore it. When it applies it, it MUST keep `id` and `name`. A host MUST NOT rely on a key being absent.
6. **Text.** Every string in a reply is valid UTF-8. A plugin drops a record it cannot represent as valid UTF-8; `counts.presets` counts what `list` returns.
7. **Base64.** Every `state` is RFC 4648 section 4: the standard alphabet, `=` padding, no line breaks. The schema pattern states the shape.
8. **Check order for `load`.** The request function checks what it can know before it asks the plugin: `unsupported` (op not offered), `busy` (still building), `bad_request`, `not_found`, `needs_authorization` (the plugin reports `authorization.state` `needed`), `unsaved` (the plugin reports `modified` and `discardEdits` is not set), `rate_limited`. Then it calls the plugin's own load callback. Only that callback knows `not_available` and `not_entitled` for a preset, and `denied` for a policy, so they come after the checks above. The callback may also answer `busy` or `failed`. A helper MAY answer `not_available` earlier for a record that says `available:false`. A request that is refused or answered `busy` does not spend allowance (3.2). A host cannot rely on `not_entitled` or `not_available` taking precedence over `unsaved` or `rate_limited`. `referenceState` follows the same order without the `unsaved` step. A plugin that offers `exportState` SHOULD answer `not_entitled` before `denied`, so a host can show `acquire` before a capture policy.
9. **Record size.** A plugin SHOULD keep one record under 1 MiB and nested at most 62 levels deep, counting the record as the first level: a host refuses a reply nested over 64 levels, and a record sits two levels down in it. A host drops a record that breaks either rule.

### 6.5 Paging, cursors and revisions
- A **cursor** is an opaque string issued by the plugin. A host omits it on the first request and afterwards passes back the `next` of the previous reply unchanged; it MUST NOT construct, parse or modify one. A cursor may be long.
- A cursor the plugin did not issue, a malformed one, or one issued for a `revision` that is no longer current is answered `bad_request`; for the merely stale case the `message` is `stale_cursor`. A plugin never restarts a listing silently. The same rules apply to `collections` and `collection`. (The `events` cursor follows its own rule, 6.6.)
- `revision` MUST change whenever any value returned by `list`, `get`, `collections`, `collection` or `hello.packs` changes. A hash of the record contents satisfies this; a hash of the ids alone does not. A catalog compiled in, with no value that depends on user data, installed content or entitlement, may use the plugin version. `list` returns the `revision` current when that page was produced, and it equals the `hello.revision` of that moment.
- A host that sees `revision` change between two pages of one listing discards the pages it holds and starts again from the first page, at most 3 times; after that it keeps nothing from the listing and tries again later.
- An error part-way through a listing (anything but `busy` or `rate_limited`, which it waits out) leaves the host with nothing from the incomplete listing: it marks the catalog incomplete and retries from the start later.

### 6.6 Events
`events` is a pull model. `next` is REQUIRED in every reply; the cursor is opaque and may be long, and a host passes it back unchanged as `since`.
- A first call, without `since`, returns `events:[]` and a `next`.
- A `since` that is unknown, too old or garbage is not an error. The plugin answers `events:[{type:"catalogChanged", revision:<current>}]` (exactly that one event) and a current `next`. A plugin whose event queue overflowed gives the same answer, so a host is never left believing it has seen everything.
- Event types and their required keys: `presetChanged` (`id`), `loaded` (`id`), `loadFailed` (`id`, `error`: an error object as in section 6), `catalogChanged` (`revision`), `authorizationChanged` (`state`: `ok | needed | limited`). A host ignores an event whose type it does not know.
- A host without `events` polls `hello.revision`.
- A plugin posts `authorizationChanged` to the `events` of every instance (6.9).

### 6.7 State kinds
`stateKind` is a free string that tells a host how to read `state`. A host that does not recognise it MUST NOT guess (6.1). A plugin that defines a kind names it after itself, with a version where the payload may change. `juce.setStateInformation[/<variant>]` is the general form for bytes that replace `fullState["jucePluginState"]` and nothing else. The kinds used by the reference plugins (`juce.setStateInformation/surge-fxp`, `au.fullState/juce-getStateInformation`, `odin2.presetrelay.ref/1`) are listed in `plugin/guide/IMPLEMENTING.md` 8.2. The spec's own test vectors use `vendor.x.*` kinds.

### 6.8 Building and general rules
- **Building.** A plugin still building its catalog (reading cards, indexing files) sends `building:true` in `hello` with a `revision` that differs from the one it will have when finished, and answers `busy` to every op except `hello` and `events` (`list`, `get`, `collections`, `collection`, `load`, `current`, `entitled` and the rest). When it is done it **leaves `building` out** of `hello` (absent means not building) and `revision` takes its final value. A fresh instance starts the build again, so a host keeps the instance it asked, polls `hello` every 1 to 2 seconds (up to about a minute) and never opens a new instance to retry.
- **Rules.** All requests are safe off the audio thread. A plugin that cannot answer yet returns `busy`. A host retries `busy` and `rate_limited` only where this document says so: `hello` while `building` (above, about a minute) and inside one listing (6.5), where one budget covers every wait. Nothing else is retried automatically. A plugin never throws or crashes across a doorway: an internal failure is a `failed` reply.

### 6.9 Authorization
Some plugins stop producing sound until the user activates or re-activates them. Listing and describing presets (level 1 and the metadata of `get`) keeps working.
- When a host asks for something that needs an authorized plugin (`load`, `exportState`, `referenceState`), the plugin answers `{ok:false, error:{code:"needs_authorization", reason:"expired | not_activated | offline | revoked | other", message}}` instead of loading a silent or demo preset. `reason` is optional, is for the host's message and never for logic, and never carries a licence key, serial or account name.
- The user has to act in the plugin. A `load` with `reveal:true` SHOULD also bring the plugin's own window forward. The host stops auditioning that plugin, tells the user, does not retry in a loop, and tries again when an `authorizationChanged` event says `state:"ok"` or when the user asks.
- `needs_authorization` differs from `not_entitled` (the user does not own that pack at all) and from `denied` (the maker's policy refuses this request). Here the user owns it and a step in the plugin will fix it.
- **Asking without trying.** Authorization is plugin-wide, not per instance. (a) The plugin states it as `authorization:{state:"ok"|"needed"|"limited", reason?}` in `hello` and in `current`, answered the same by every instance. It is a snapshot, not cached by `revision`, and a host asks again (`hello` is cheap) before listing a plugin's presets as playable, before background work and after a refusal. (b) A plugin posts `authorizationChanged` to the `events` of **every** instance it has, not only the one where the user acted. A host that creates an instance later reads the state from `hello` or `current`, and never relies on the event alone.
- **Limited.** `state:"limited"` means the plugin is playable but restricted. `reason` is optional and is `trial` or `demo`. It is not an error: `load` works as usual and the plugin does not answer `needs_authorization` for it. A host marks the plugin's presets as limited and carries on.

## 7. Rights and ownership (advisory)
```
"rights": { "level": "free | restricted | private", "license": "...", "pack": "pack id", "terms": "uri", "acquire": "https uri" }
```
`acquire` is where a user can get or unlock the content (a store or activation page), for a host that shows it after a `not_entitled` refusal. It is a link to show, never to fetch automatically (section 8). Only `https` links are valid for `acquire`, `terms` and `preview.audio` (5.2.4): a plugin never emits another scheme, and a host that receives one, or one that fails the link rules of section 8, treats that field as absent.

**Players.** A plugin that hosts other makers' content (Appendix E.2) reports the content owner's `rights`, `terms` and `acquire` per pack; its own are used only for content it owns itself.

**Packs.** Rights and policy often belong to a pack, not to each preset. `hello` may carry `"packs": [ { "id": "...", "name": "...", "rights": {...}, "policy": {...} } ]`. A preset whose `rights.pack` (or, when that is absent, `pack.id`) matches takes the pack's `rights` and `policy` unless its own record states them (resolved per key, narrowest scope wins, 3.4; when `pack.id` and `rights.pack` differ, `rights.pack` wins). A plugin with many packs sends this once instead of
repeating it on every record. Only packs that carry rights or policy need to be listed.
`free`: may be shared and used by anyone. `restricted`: may be shared, but only a user who owns `pack` can use it (the recipient's host asks `entitled`).
`private`: not to be shared. **Absent `rights` = unspecified**: a host neither asserts nor blocks. Provenance stamp for a patch saved from a relay
preset: `{ "relay":1, "plugin":"<id>", "preset":"<id>", "pack":"<id>", "rights":"...", "revision":"...", "stamped":"ISO-8601" }`. A user can drop a stamp;
rights and policy are courtesy labels, not DRM, and create no legal obligation either way. `entitled` answers stay on the machine. Legal review is recommended
before makers rely on the level names.

### 7.1 Telling the host a protected preset is loaded
When the user picks a preset in the plugin's own browser, only the plugin knows which one is loaded. A plugin that ships restricted or private content SHOULD answer `current` with `rights` for whatever is loaded, and keep doing so while the user edits it. A host that passes a plugin's parameters or state to anything outside the user's control (an AI assistant, a cloud service, a shared session) SHOULD refuse while `current.rights.level` is `restricted` or `private`. It may still pass the preset's name, tags and a measured audio description. If every preset a plugin ships is protected, the plugin-wide `policy` (3.4) in `hello` says so at level 1 and `current.rights` is not needed.
The user can switch presets between a check and a read, so a host checks immediately before each read and treats an error or a missing answer as "unknown", never as "free" (for a plugin that declared protected content, 7.2). `current` over the Audio Unit v2 property works only in-process, so a host that keeps crash protection (section 8) usually cannot ask a v2 plugin for it. Plugins with mixed content SHOULD therefore ship AU v3 or VST3/CLAP, or state protection at level 1 (`hello.policy`, `hello.packs`). Details: `host/guide/HOSTING.md` (section 8).

### 7.2 What a host does with it (protective defaults)
The plugin states what it expects; the host decides what to honour. Hosts that choose to honour paid content SHOULD resolve a preset's rights and policy (preset, then pack, then plugin, 3.4) and, where a key is absent for a `restricted` or `private` preset, treat it as follows:

| level | `ai` / `training` | `share` | `render` | `capture` | `analysis` |
|---|---|---|---|---|---|
| `restricted` | deny | allow only to a recipient who owns `pack` (ask `entitled`) | ask | allow | allow (names and measurements reveal little) |
| `private` | deny | deny | deny | deny | ask |

An explicit key always overrides the default, in both directions. A preset whose rights are unknown is treated as `restricted`, never as `free`. A preset is unknown when the plugin declared restricted or private content somewhere (a record, `hello.packs` or `hello.policy`) and `current` gives an error or no answer for what is loaded. A plugin that declared no such content has unspecified rights: a host neither asserts nor blocks, even when the plugin offers no `current`.
- **`render`** is audio that leaves the machine. A host's own local previews and measurements count as `analysis`.
- **`share: deny`** is a notice, not a lock. A host without a way to send a patch to another person SHOULD show a clear notice on export or when it builds a shared session, and MAY block it.
- **`capture`** governs what a host takes by itself, not the user's own save. When the user presses a save or add-to-library control in the plugin's own window, a host MAY allow it and SHOULD mark the copy `restricted` (with the provenance stamp, 7). A host SHOULD still refuse a `capture: deny` preset to an automated or AI-driven save and to `exportState`.

The table is guidance for hosts, not a wire format. The reasons are in `host/guide/HOSTING.md` (section 8).

## 8. Host behavior and security
Hosts MUST:
- treat all data as untrusted: size limits (replies over 16 MiB are an error; requests are at most 64 KiB), caps on text, tags and pages, no code execution, no automatic fetch of `uri` fields. The caps and the reference host's values are in `host/guide/HOSTING.md`. A whole listing is bounded too, in bytes, in values and in time;
- strip control characters, bidirectional-override characters and format characters (the characters that draw nothing: zero-width space, word joiner, soft hyphen, byte order mark, tag characters and similar; the joiners U+200C and U+200D stay) from every text field before showing it, and check every enumeration value;
- refuse a record whose id has a control character, a bidirectional control or an invisible character. An id is never altered;
- treat `acquire`, `terms` and `preview.audio` as absent unless they are `https` URLs with no user information and a public-looking host name: ASCII, at least two labels, not `localhost` or below it, no IP address in any spelling, no IPv6 literal, and a port, if given, from 1 to 65535. The exact lists are in `host/guide/HOSTING.md`;
- ask a v2 plugin from a **disposable helper process** with a hard timeout (4.3);
- obey `rate_limited` and `busy`: wait as long as they ask, retry only where 6.5 and 6.8 allow, never loop;
- never circumvent protection: do not decrypt, unpack or work around a plugin's own protection to learn what it chose not to share. Use what the maker exposes through the relay and what is openly on disk or in the plugin format; the relay is opt-in by the maker;
- not load plugins to ask whether they take part when discovery information says they don't (3.3), unless the user turned on scanning or asked;
- when `current` reports `rights` of `restricted` or `private`, do not expose that preset's parameters or state to outside services (7.1);
- when a plugin answers `needs_authorization`, stop auditioning that plugin, tell the user and not retry in a loop (6.9); treat `denied` as final for that request (3.1);
- never present itself as another host (name, bundle identifier or executable path) to get past a plugin's check of which host loaded it; a plugin that refuses an unknown host is asked through discovery information and its manifest instead (`plugin/guide/IMPLEMENTING.md` 6g);
- strip `authorization` from a `hello` reply before caching it (it is a snapshot, 6) and cache the rest by `revision`; run the plugin's operations off the audio thread; honour `rights`, `policy` and `available`; never send `entitled` answers off the machine;
- use `ops`, not `access`, to decide what to call; without `entitled` treat every id as `unknown`; without `events` poll `hello.revision`; without `current` treat a load as unverified;
- use the timeout and `retryAfterMs` rules of 3.2.

Plugins SHOULD answer quickly, keep replies small, never block on UI, and make `load` safe when no audio thread is running. A plugin gives `location.uri` as a path relative to its content folder, never an absolute path (it can contain the user's account name); `relaycheck` fails a plugin that does otherwise. A kill switch is encouraged.

## 9. What this gives a host that the formats do not
All optional: audition hints (5.5), a semantic parameter map (`params`) and controller routing (`controls`), availability (5.2.1), state portability (5.2.3), change events (`events`), state without audible switching (`exportState`), and a plain-language `description` for hosts that search or recommend.

## 10. Versioning, compatibility and extension
- `relay` in `hello` is the **major version**, an integer (currently 1). Within a major version changes are **additive only**. A host that meets a major version it does not implement treats the plugin as not taking part. The request key `v` is informational in major 1 (6.4).
- **Additive** (allowed within major 1): new operations; new optional request arguments; new optional keys in replies and records; new values of an enumeration; new error codes.
- **Breaking** (needs major 2): removing or renaming an operation, argument or key; changing a key's type or meaning; making an optional key required; changing what an existing error code means.
- **What receivers do, so additive changes never break anyone:** a plugin MUST answer an unknown operation with `unsupported` and MUST ignore unknown request keys; a host MUST ignore unknown reply and record keys, MUST treat an unknown enumeration value as unspecified, and MUST treat an unknown error code as `failed`. The schema describes what a conforming plugin emits today: a host MUST NOT reject a reply for an unknown enumeration value or an unknown key, and uses the schema to check plugins, not to accept replies.
- **Vendor extensions** are namespaced: keys as `vendor.<name>.<key>`, operations as `vendor.<name>.<op>`. They need no registration and MUST NOT change the meaning of anything in this specification. A plugin MAY list a vendor op in `ops` and answer it with any reply that has a boolean `ok`; the schema accepts such a request and describes no reply for it.
- **Deprecation:** a feature is marked deprecated here for at least one revision before it is removed in the next major version; plugins and hosts keep accepting it in the meantime.
- A new major version uses a new channel name, property id, interface id and extension id, so two majors can live side by side in one plugin.
- **Status.** This is a draft. The conditions for 1.0 and the test materials are in `docs/BACKGROUND.md`.

## 11. Reference implementations and test tools
The helpers, doorways, conformance tools, reference plugins and measurements are listed in `docs/BACKGROUND.md` and `STATUS.md`. `plugin/guide/IMPLEMENTING.md` lists which helper implements which operation. A shipping third-party plugin and a DAW-side check are not done yet.

## 12. Extending this
The structure is the point. Vendor-prefixed keys and unknown-ops-are-`unsupported` mean additions never break existing plugins or hosts. New levels, operations, fields and doorways, forks and completely different designs are all welcome.

## 13. Open questions
- Confirm the CLAP extension id (`presetrelay/1`) with the CLAP maintainers. The VST3 interface id is assigned (4.4); the AU property number is arbitrary and stays.
- Governance beyond "nobody owns it": a neutral home and a note on how changes are made; a freeze of v1 once two plugins and two hosts agree.
- The shared vocabularies for `character`, `timbre`, `effect` and parameter roles: who publishes and maintains them.
- Windows and Linux manifest and discovery locations.
- Whether the `stateKind` list (6.7) should become a maintained registry or stay informative.
- Plugin-level links between versions or siblings. Considered and not specified: they tie one plugin's declaration to other plugins' ids, which it cannot keep current. Revisit when a maker asks.

## Appendix A: what a plugin must answer, per level (a conformance checklist)
- **Level 1:** `hello` (with `relay` integer, `plugin`, `access`, `ops`, `revision`), `list` with paging (every reply carries `revision`), `get`; optionally `collections` and `collection`.
- **Level 2:** + `load` (a synchronous load is in effect on return, or `busy`; honours `rate_limited`), `current`, `entitled`, `events` (every reply carries `next`), and optionally `referenceState` (E.1). A plugin MAY leave any of these out of `ops` (3.1).
- **Level 3:** + `params`, `controls` and `audition` in records.
- **Level 4:** + `exportState`.
- **Every level:** the validation rules of 6.4 (caps, `bad_request`, unknown keys ignored, vendor ops `unsupported` when unknown), the cursor rules of 6.5, the `busy` rule while building (6.8), and an `unsupported` answer to every op not listed in `ops`.
A host validates that `hello` is a dictionary with an integer `relay`, that ids are 1 to 512 bytes without control characters, and that replies are within the caps of section 8.

## Appendix B: error codes
`unsupported` the op isn't offered (or is unknown); `not_found` unknown id; `busy` try later (also while building); `rate_limited` wait `retryAfterMs` (always present); `bad_request` malformed request, bad or stale cursor (`message:"stale_cursor"`), id over 512 bytes or with a control character, `limit` below 1, `entitled` without `packs` or `ids`, request over 64 KiB;
`not_available` content not installed; `not_entitled` the user doesn't own the pack; `needs_authorization` the user owns it but the plugin must be authorized or re-authorized in its own window (6, optional `reason`); `unsaved` loading would discard unsaved edits (retry with `discardEdits:true`); `denied` the plugin's own policy refuses this request (for example `capture: deny` on `exportState`); `failed` anything else, including a reply that would exceed 16 MiB and any internal error. A host treats an unknown code as `failed`.

## Appendix C: change history
`CHANGELOG.md` lists what changed between drafts.

## Appendix D: ideas, not built
Not part of this specification (`docs/BACKGROUND.md` lists them). One name is reserved: `search` (level 3), plugin-side search for catalogs too big to list. No helper implements it and a plugin answers it with `unsupported`.

## Appendix E: sample players, reference state and optional conventions
E.1 is built in the helpers, schema, relaycheck and the Odin 2 demo. E.2 and E.3 are conventions that need no code except one optional `hello` flag. E.4 is an optional draft marker in saved state. E.5 is an optional convention for the format's ordinary current-preset name.

### E.1 Reference state, made by the plugin without loading (`referenceState`)
A host's saved patch should reopen on the right preset without containing the preset, and `exportState` (level 4) gives away too much for that.

`referenceState {id}` (level 2, since it gives away nothing `load` does not) returns `{ok:true, state, stateKind, portability:"reference", requires:[{kind:"pack", name:"..."}]}`. The state is a small blob that, when the host later restores it into the plugin with the plugin's own state API, makes the plugin load preset `id` from its own library. The program itself stays inside the plugin. The plugin chooses how: a library path, a name, an index, or a short random token that only the plugin can resolve. It MUST NOT contain the program, samples or anything decrypted. The reply carries `requires` (5.2.3) so a host can show what the patch needs. Errors are the ones `load` gives (`not_found`, `not_available`, `not_entitled`, `needs_authorization`, `busy`, `failed`). The `state` is at most 8192 characters of base64 (6144 decoded bytes), so a plugin that cannot point at a preset that cheaply does not offer the op. A plugin and a host both refuse a larger one (`failed`). `capture: deny` does not govern this op (3.1); `denied` is how a plugin withholds it. The op does not switch the loaded preset. A plugin that offers `exportState` may also offer it.

**Open question: restoring a reference the plugin cannot satisfy.** Restoring uses the plugin's own state API, not the relay, so the relay cannot answer an error there. Proposed: the host asks `entitled` for the packs in `requires` and reads `authorization` (6.9) before it restores, and a plugin that cannot satisfy a reference loads nothing and says so in its own window. A relay-visible check (`op:"checkReference"`) is left to a real implementation.

### E.2 Sample players that host other makers' libraries
A sample player is one plugin with thousands of instruments from other makers, so one adopter covers every library inside it. Rules:
- A record's `pack` (5.2) names **the library**. A player SHOULD also set `fields.library` to the same name if it has fields, and put the library maker in `creator` or `vendor.<name>.maker`.
- `rights` and `policy` (3.4, 7) belong to the library, so a player states them once per library in `hello.packs`, as the **content owner's** rights, terms and `acquire`. With no statement from the owner it leaves `rights` out and does not invent one.
- A record id MUST NOT be an absolute path or contain the user's home folder, and a player MUST NOT put one in `location` either: ids travel in saved projects and would leak the user's account name and disk layout. Use a relative path under the library or an opaque id (5.2).
- `revision` MUST change when a library is added or removed (6.5).
- A library that is not installed, not licensed or on an offline volume is listed with `available:false` and an optional `unavailableReason` (5.2.1), and `load` answers `not_available` or `not_entitled`.
- `entitled` answers per library; `authorization` (6.9) is plugin-wide.

### E.3 Accessibility profile (informative; no relay call)
A plugin whose own interface follows a few accessibility conventions lets a host search its browser and load a preset by name without the relay: a search field titled `Search` that accepts a set value, result rows that carry the exact preset name and load it when pressed, a browser that stays reachable after a load, and results that refresh when the search value is set. A plugin that follows the profile says so in `hello` as `plugin.accessibilityProfile:1`. The schema accepts any integer of at least 1 and `relaycheck` accepts only 1, the only value defined. A host acts only on the user's explicit request, never in a bulk loop. It respects `rate_limited` and `needs_authorization` if it also speaks the relay, and it never works around anything (section 8). The full profile, with its findings and limits, is in `docs/ACCESSIBILITY-PROFILE.md`.

### E.4 State marker in saved state (draft, optional)
A host cannot ask `current` of an instance it runs out of process, but it can read a plugin's saved state through the format's normal state API. A plugin that records which catalog preset it has loaded inside its own saved state lets a host label an instance, a preset inside a saved project, and the preset behind a saved channel strip or patch file, without calling the relay and without loading the plugin.

**Marker.** A JSON object (schema `stateMarker`):
```
{ "relay": 1, "id": "<catalog id>", "modified": true }
```
`relay` and `id` are required; `modified` and `revision` are optional (`revision` is described below); no other key is allowed (the schema and `relaycheck` refuse one). It carries no rights, no policy and no names: a host looks those up by `id` in the catalog it has cached, and never takes rights from the marker.
- **`id`.** Follows the id rules (5.2). A plugin writes `id` only when it knows that the loaded preset is a catalog preset and its `idStability` (6) is `permanent` (including when absent) or `per-install`. A plugin whose `idStability` is `session` MUST NOT write an id. An id from a `per-install` plugin is meaningful only on the machine that wrote it; a host that finds no such id in its cached catalog treats the preset as unknown.
- **`revision`.** The catalog revision (`hello.revision`) when the marker was written, at most 256 characters. A plugin SHOULD NOT write it, because the revision changes on any catalog change, so the saved state bytes would change although the preset did not, which breaks a host's de-duplication by hash. A host looks the preset up by `id` and MUST NOT require `revision`. The reference helpers leave it out unless the plugin opts in.
- **`modified`.** `true` when the user has edited the preset since it was loaded, `false` when not. A plugin that does not track edits omits the field.

**Carrier.** Audio Unit: the top-level key `PresetRelay` in the state dictionary the plugin returns, beside the plugin's own keys, with the marker as a dictionary. For Audio Unit v2 that dictionary is the `kAudioUnitProperty_ClassInfo` property; for v3 it is `fullState`, and `fullStateForDocument` as well when the plugin overrides it. A plugin ignores the key when it restores state (it MUST tolerate it and drop it) and MUST NOT hand a restored marker back as it was: after a restore it writes the marker again from what it actually loaded, or removes it. A host that does not know the key passes it through untouched. A framework that builds the state dictionary itself (JUCE) needs a hook to add a top-level key (4.3). This is the only carrier defined in this draft. For formats whose state is an opaque byte stream (VST3, CLAP) nothing is defined.

**Host rules.** The marker is a hint, never proof, and reflects the last state the host read. A host reads it only when it already reads state, off the main thread, with a timeout, never on a timer. It validates the object and `id` like any plugin text, ignores a marker whose `relay` is not 1 or whose shape is unknown, and never writes one. A missing marker means unknown, not "nothing loaded". A host that needs rights treats a preset whose live state is unknown as `restricted` when the plugin declared protected content (7.1, 7.2). A composite (5.2.2) is recorded by its own id, or by no marker. Reading procedure: `host/guide/HOSTING.md`.

**Plugin rules.** The marker is optional at every access level. It MUST NOT change how the plugin loads its own state. It SHOULD stay under 1 KiB. A plugin updates it only when the loaded preset changes, never on a timer, sets `modified:true` after edits if it tracks them, and removes the marker when it cannot tell what is loaded, so it never leaves a stale `id`.

### E.5 Current preset name in the format's ordinary current-preset mechanism (draft, optional)
A plugin that loads a preset through its own means usually leaves the ordinary current preset at its default ("Untitled"), so a host that reads only the format's ordinary state sees no name. The marker (E.4) carries the id only. A plugin SHOULD, at every access level, also report the name of the loaded catalog preset through the format's ordinary current-preset mechanism, where one exists:
- Audio Unit v2: `kAudioUnitProperty_PresentPreset` (an `AUPreset` with `presetNumber` -1 and the name), which the `name` key of the state dictionary (`kAudioUnitProperty_ClassInfo`) also carries.
- Audio Unit v3: `AUAudioUnit.currentPreset`.
- Other formats with an equivalent: described only; nothing here is normative beyond "where one exists".

The name is the `name` of the catalog record, as display text only. It is untrusted: a host sanitizes it like any plugin text, takes no rights or identity from it and never resolves it back to a preset (the marker's `id` does that). A plugin keeps it to at most 128 bytes of UTF-8, cut on a code point boundary. It may stay after the user edits parameters. When the plugin cannot tell what is loaded, it reports no catalog name and keeps its ordinary default. This adds no list of presets: a plugin offers at most the one current entry. `relaycheck` prints a note, never a failure, when the name is empty, `Untitled` or not the record's name.
