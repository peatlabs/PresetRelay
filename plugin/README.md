# PresetRelay for plugin makers

You've put real work into your presets, but most hosts can't see them. They only see the plugin. PresetRelay is a small, open, optional add-on that lets your plugin give a host its preset list: names, categories, tags and packs. You can ship that list as a simple file, so a host can show your presets without even loading the plugin.

If you allow it, the user can pick a preset in the host, and the host asks your plugin to load it. Your plugin does the loading, just like it always does. So it can still check the user's license, refuse a preset they don't own, or say they need to sign in.

PresetRelay never hands the host your preset files, and your encryption stays as it is. Once a preset is loaded, the host can save your plugin's state the normal way, just as a DAW does when it saves a project. PresetRelay can't change that, but you can limit how fast a host loads presets. A host only gets a preset's saved state through PresetRelay if you turn that on yourself.

You choose how much to share, from just the list, to loading, to parameter details. You can change that in any update. A host that doesn't use PresetRelay changes nothing for your plugin.

Here's where to go next:

- Read this page first.
- Follow [`guide/IMPLEMENTING.md`](guide/IMPLEMENTING.md) to add it to your plugin. Section 2 helps you pick a level.
- Look up exact request and reply formats in [`../spec/SPEC.md`](../spec/SPEC.md). Its first section is the whole protocol on one page.
- If you make a format wrapper, read [section 6i](guide/IMPLEMENTING.md#6i-format-wrappers). The wrapper has to pass requests through to the plugin inside it.

## What you'd need to do

It depends on how far you want to go:

- **Just a list, with no code:** add a `manifest.json` file.
- **Already using CLAP preset discovery:** `tools/clap-to-manifest` can make that file for you. It's a snapshot, so run it again when your presets change.
- **A live list, and loading:** copy the helper for your format, then give it your preset list and a load function. Audio Unit v2 plugins built with JUCE also need a small patch.
- **Parameter details or saved state:** add these on top, only if you want to.

The rest of this page has the details.

## Choose a level

You pick one level for each plugin. You can ship it switched off and turn it on later. Hosts work with whatever level you pick.

| Level | What you add | What a host can do |
|---|---|---|
| **Manifest file (no code)** | A `manifest.json` next to the plugin | Read your preset list without loading your plugin |
| **1. Catalog** | `hello`, `list` and `get`, plus `collections` if you have them | Read the same list live, so it always matches what the user has installed |
| **2. Audition** | `load`, `current`, `entitled`, `events` and `referenceState` | Load one preset at a time so the user can hear it |
| **3. Insight** | `params`, `controls` and `audition` hints | Use your real control names instead of "Parameter 17" |
| **4. Open** | `exportState` | Save your presets into its own library as playable patches |

Each level shares more than the one before it. Level 4 shares the most, so you decide it preset by preset.

Here's what each one involves:

- The manifest comes from `tools/manifest.py`.
- Level 1 means copying one helper file and handing it your list.
- Level 2 adds a `load` callback and a license check.
- Level 3 needs names and ranges for your parameters.
- Level 4 hands over state you already save.

## What a host can and cannot get

A host only gets what your plugin answers. Your plugin checks its own license on every request and applies its own limits. The `rights` and `policy` fields are requests, not locks. Honest hosts follow them, so only hand out what you're comfortable giving to anyone who asks. The details are in [`../docs/SECURITY-MODEL.md`](../docs/SECURITY-MODEL.md).

## Locked and paid presets: how to honor them

Your own licensing is what protects paid content. You decide whether a locked preset is listed at all, your plugin refuses to load one the user doesn't own, and you can limit how fast a host loads. The steps are in [section 7a of the guide](guide/IMPLEMENTING.md#7a-locked-and-paid-presets).

## What to copy

Copy only the files for your plugin format. None of them needs anything else. The paths start in this folder. For C++, use the single header `single/PresetRelay.hpp`. It needs C++17. The files in `sdk/cpp` are the same code split up, if you'd rather read or copy those.

| Your plugin | What to add |
|---|---|
| Any format, manifest only | A `manifest.json`. Start from `guide/manifest.example.json`. |
| Audio Unit v2 with JUCE | `single/PresetRelay.hpp` and the JUCE patch for your version from `sdk/juce/`. Then define `PRESETRELAY_JUCE_HOOK=1`, or the hook stays off. Define `PRESETRELAY_WITH_AU` in the Objective-C++ file that includes the header. See `sdk/juce/README.md`. |
| VST3 | `single/PresetRelay.hpp` and `sdk/vst3/PresetRelay_VST3.h` |
| CLAP | `single/PresetRelay.hpp` and `sdk/clap/preset_relay.h` |
| Swift, Audio Unit v3 | `sdk/swift/PresetRelay.swift` |
| C, Rust, Zig or another engine | `sdk/c/preset_relay.h`, `sdk/c/preset_relay.cpp`, `sdk/cpp/PresetRelay.h` and `sdk/cpp/PresetRelayCatalog.h` |

## Using the helpers safely

Copy the helpers into your project instead of downloading them during your build. Pin your copy and read each upgrade before you take it. Every helper also has a switch to turn it off, so you can ship it dark. See [section 9a of the guide](guide/IMPLEMENTING.md#9a-using-the-helpers-safely).

## Check your work

`relaycheck` opens your plugin the way a host would and tests it. It runs on macOS. From the top of the repository:

```
plugin/relaycheck/build.sh
build/relaycheck <plugin>
```

It takes a `.component`, `.vst3`, `.clap`, or an app with an Audio Unit v3 extension. See [`relaycheck/README.md`](relaycheck/README.md) for options.

Two other tools can help:

- `python3 tools/vectors.py replay <your program>` runs a fixed test conversation against your code, in any language.
- `presetrelay-scan` shows your plugin the way a host reads it. See [`../host/README.md`](../host/README.md).

Corrections and better ideas are welcome. Nobody owns PresetRelay.
