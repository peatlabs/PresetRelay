# Prior art

Short version: pieces exist, but nothing offers a format-neutral, cross-format, rich-metadata way for a host to
read a plugin's *internal* library. Nothing found for Audio Units at all. Web search only, not exhaustive.

| Existing thing | What it covers | Gap this project fills |
|---|---|---|
| **CLAP preset-discovery** (open, MIT; u-he + Bitwig) | Plugin lists presets: id, name, creator, description, tags/features, soundpack, file locations; host loads one. Bitwig 5+ uses it. | CLAP only (no AU, no Logic). **Measured on one Mac: 1 of 9 installed CLAP bundles implements it (u-he's Zebra2 and ZebraHZ); the installed Surge XT 1.1.0, Vital, Soundbox, TX16Wx, sforzando and FSVR do not (current Surge XT source and the Surge fork's CLAP build do provide it).** The best base to align with, and for CLAP the first thing a host should read; the relay adds only collections, rights, controls, params and audition hints. |
| **AU factory presets** (`kAudioUnitProperty_FactoryPresets` / `factoryPresets`) | Flat list of index + name, for hosts to pick by index. | No tags/categories/metadata. A survey of real AUs found most return nothing, placeholders (`<empty>`), or 128 identical "Prog N" slots ([yahaha #452](https://github.com/satoramoto/yahaha/issues/452)). **Measured on one Mac:** of 213 instruments, 92 return a list, but only 13 are real names (Dexed, OB-Xd, Miniraze, VirtualJV and a few more); the rest are `Untitled`, `<disabled>`, `Set List Slot N` and the like. |
| **AU `messageChannel(for:)`** (macOS 13+) | Apple's generic named dictionary channel between host and AU. | It is only a pipe: no defined content. The v1 channel lives here. |
| **VST3 `IUnitInfo` program lists + PresetAttributes** | Named program lists, some attributes (style, character, state type). | Thin metadata, no collections, no rights, no load-by-id outside the list model. **Measured on one Mac: 57 of 152 instrument plugins expose program lists, all of them MIDI program-change placeholders; none lists real presets.** Partly reusable. |
| **MIDI 2.0 Property Exchange ProgramList** (MIDI Association, M2-107) | Program names/categories for bank-select + program-change devices. | Limited to bank/program addressing; spec is behind MIDI Association membership; little instrument adoption. |
| **NKS** (Native Instruments) | Rich tags in `.nksf` files + NI's own database; controller maps. | Proprietary format with a partner programme; preset data lives in files and a vendor database rather than being asked of the plugin. Not an open standard. |
| **Vendor browsers** (Arturia, Softube, Serum, Kontakt, UVI...) | Rich, private. | Walled per vendor. |
| **AudioKit / AudioKit Pro** | AU host/dev tooling (e.g. AudioUnitManager test host); no preset-catalog standard found. | Nothing equivalent found. |
| **Pulp** (a plugin framework, found by search) | Advertises factory presets over AU v2/v3 using the standard factory-preset mechanism. | Standard mechanism only, so inherits its limits. |

## Takeaways
- Align field names with CLAP preset-discovery; reuse VST3 attribute names where they match.
- The "rights / entitlement" idea has no equivalent anywhere found.
- Collections/playlists, paging for huge catalogs, a change-revision token, state export by id, and
  AI-oriented descriptors (see the spec) are also not in any of the above.
- Worth contacting later: CLAP maintainers (could this be a CLAP extension too?), Bitwig, the Pulp authors.

## Sources
- [CLAP preset discovery discussion](https://github.com/free-audio/clap/discussions/295), [u-he CLAP](https://u-he.com/community/clap/), [CLAP spec](https://github.com/free-audio/clap)
- [AU factory preset survey](https://github.com/satoramoto/yahaha/issues/452)
- [VST3 IUnitInfo (dplug bindings)](https://dplug.dpldocs.dlang.org/dplug.vst3.ivstunit.IUnitInfo.html)
- [MIDI 2.0 Property Exchange](https://midi.org/midi-2-0-property-exchange/)
- [NKS overview](https://blog.native-instruments.com/what-is-nks/)
- [AudioKit AudioUnitManager](https://github.com/AudioKit/AudioUnitManager)
- Apple SDK header `AUAudioUnit.h` (`messageChannelFor:`, `AUMessageChannel`)
