# Background to the specification

Informative. Nothing here adds a requirement. These parts used to sit in `spec/SPEC.md`; the specification keeps the rules and points here for the reasons, measurements and status.

## Format survey (spec 1.1)

The relay exists only for what the plugin formats cannot carry. Measured on one Mac with 219 installed instruments (method and raw numbers in `dev/probe/RESULTS.md`, "Format survey"):

| Data a host wants | Audio Unit | VST3 | CLAP |
|---|---|---|---|
| Preset names | `factoryPresets`: 13 of 213 plugins list real names; the rest give one "Untitled", `<disabled>`, "Set List Slot N" or "Prog N" | `IUnitInfo` program lists: 57 of 152 expose lists, and every one is MIDI program-change placeholders ("Program 001", "ProgramChange1"); none listed real presets | preset-discovery: yes, where implemented (**1 of 9 installed CLAP bundles**: u-he; the installed Surge XT 1.1.0, Vital, Soundbox, TX16Wx, sforzando and FSVR do not; current Surge XT source and the Surge fork's CLAP build do provide it) |
| Tags, categories, creator, description, pack | not in the format (a preset is a number and a name) | `.vstpreset` info chunk, files only; not in program lists | preset-discovery: yes |
| Load one by id | by index only, if the list is real | by program index only | `preset-load` (needs the plugin to implement it) |
| Collections / favorites | no | no | favorite flag only (`IS_FAVORITE`); no collections |
| Rights and ownership (`entitled`) | no | no | no |
| Plain-language parameter roles, controller routing (`controls`) | no | no | no |
| Audition hints (notes, range, tempo, input type), availability | no | no | no |
| The preset's saved state without loading it | no | no | no |

Reading it: **for Audio Unit and VST3 the relay fills a real hole** (nothing carries metadata). **For CLAP, preset-discovery already covers names, tags, creators, descriptions and loading**, so a CLAP plugin that implements it needs nothing from this spec for those; the relay adds only the bottom five rows. A host should therefore read CLAP preset-discovery itself (section 6.3, adapters) and use the relay extension only for the extras. The cost of a maker doing nothing is real: when the format has no field, no one is "ignoring" a feature, and when it has one (CLAP), most makers still skip it. That is why the lowest-effort path (section 4.1, a JSON file) matters more than any doorway.

## Principles (spec 2)

Each one removes a reason not to adopt.

1. **Optional and invisible.** A plugin that doesn't implement it behaves exactly as before. A host that doesn't know it never sees it. No
   existing plugin API is changed or overloaded.
2. **Smallest possible first step.** A JSON file with no plugin code is enough to take part (section 4.1).
3. **The plugin stays in charge.** It decides what to expose and how much (access levels, policy), can leave anything out, and enforces its own limits.
4. **No lock-in, no permission needed.** Open license, no registration, no branding requirement, no fees.
5. **Open schema.** A few well-known keys plus any number of vendor-namespaced fields. Hosts ignore what they don't understand.
6. **Same data, every doorway.** The data model is independent of the plugin format.
7. **Cheap for the plugin.** Hosts never ask a plugin to render audio, show UI, or do work on the audio thread. Paging and a revision token keep requests small.
8. **Honest about limits.** Rights and policy flags are advisory labels, not copy protection (sections 3.4, 7).
9. **Nothing is required of a host either.** A host may ignore it, use it only for information, or run everything through it (section 6.2). It
   changes nothing about how a host already loads, saves or recalls presets.
10. **Never an easier bulk path than doing it by hand.** The plugin can throttle and refuse (section 3.2); the relay is not a way to
    dump a library. It cannot, and does not claim to, stop someone who automates a plugin by other means.

## What throttling means in practice (spec 3.2)

A 3,000-preset library at 10 loads a minute takes about five hours, which is no easier than doing it by hand. A person auditioning presets averages a few loads a minute; a host stepping through a list for them can reach the limit and then waits `retryAfterMs`.

## From draft to 1.0 (spec 10)

This is a draft. Version 1.0 will be declared when: at least two independent plugin implementations (written by different people) pass `plugin/relaycheck` and the test vectors; at least two independent hosts use them; the open questions in section 13 that affect the wire format are settled; and the wire format has gone 30 days without a change. After 1.0 the wire format changes only additively.
Test materials: `schema/protocol.schema.json` (every request and reply), `test-vectors/` (a fixture catalog, a dialogue and valid and invalid example messages), `tools/vectors.py` (checks any implementation, any language, any platform) and `plugin/relaycheck` (opens a real plugin, macOS).

## Reference implementations and test tools (spec 11)

| Piece | Where |
|---|---|
| One-file helpers (answer the whole protocol from your presets and a few callbacks) | Swift `PRCatalog` (`plugin/sdk/swift`), C++ `presetrelay::Catalog` (`plugin/sdk/cpp`), plain C (`plugin/sdk/c`) |
| Doorways | Audio Unit v2 property + JUCE patches (`plugin/sdk/juce`, `plugin/sdk/juce/README.md`), Audio Unit v3 channel (`dev/testplugin/v3`), VST3 interface (`plugin/sdk/vst3`), CLAP extension (`plugin/sdk/clap`), manifest (`tools/manifest.py`) |
| Conformance | `plugin/relaycheck` (AU v2, AU v3, VST3, CLAP; levels 1 to 4); measured checks of `controls` against rendered audio (`dev/testhost/controlstest.swift`, `dev/testhost/qscontrols.swift`) |
| Plugins that speak it | Odin 2 (AU, JUCE 6; level 4), Surge XT (AU, VST3, CLAP; about 2,900 presets), Surge XT Effects (AU, VST3; the effect reference), QEngine, an Alesis QS emulator (AUv3, Swift; level 4), throwaway test plugins (`dev/testplugin/`) |
| A host | Patchdex (not yet released) |
| Measurements | `dev/probe/RESULTS.md`: what every installed plugin answers, and the per-format survey (1.1) |

Not yet done: a shipping third-party plugin, a DAW-side check, a real-world AUv3 other than the reference ones. pluginval (strictness 5) passes for the relay-enabled Surge XT, Surge XT Effects and Odin 2 builds. `plugin/guide/IMPLEMENTING.md` lists which helper implements which operation.

## Ideas, not built (spec Appendix D)

Not built by any implementation, so not part of the specification. Anyone may take them up.
- `search` (level 3): plugin-side search for catalogs too big to list: `query`, `limit`, `cursor` returns `matches:[{id, score}]`. The name is reserved; no helper implements it and a plugin answers it with `unsupported`.
- `languages` and localized `name` / `tags`.
- `audition.demoMidi`: a MIDI file that shows the preset off.
- `limits.concurrent`: how many requests at once (today: one at a time).
- Settings summaries in a record.
