# Where PresetRelay stands

The spec is a draft, version 0.2. It can still change, and nothing here is a standard. This page lists what's built, what I've tested and what I haven't.

## What's built

- **The spec**, plus schemas for every message, a sample catalog, a fixed test conversation and examples of good and bad messages.
- **Helpers you copy into a plugin**, in Swift, C++ and plain C. They cover Audio Unit v2 (with JUCE patches), Audio Unit v3, VST3 and CLAP. There's also a manifest file that needs no code. [The guide](plugin/guide/IMPLEMENTING.md) shows which helper does what.
- **Tools:** `relaycheck` tests a plugin on macOS. The scripts in `tools/` replay the test conversation, build manifests and check your copy of a helper.
- **Host libraries:** one in Swift for Audio Units on macOS 12 and later, with a scan tool, and a single C++ header.
- **Plugins that speak it:**
  - My fork of [Odin 2](https://github.com/peatlabs/odin2-connector/tree/connector).
  - My fork of [Surge XT and Surge XT Effects](https://github.com/peatlabs/surge-connector/tree/connector).
  - QEngine, my Alesis QS emulator.
  - A few small test plugins in `dev/testplugin/`.
- **A host:** Patchdex, my patch librarian, now in beta. Its PresetRelay support is experimental and off by default. No other host reads PresetRelay yet.

Both forks are on the `connector` branch and keep their original GPL license.

## What's been tested

- `relaycheck` passes on the Odin 2 demo, Surge XT (AU, VST3 and CLAP), Surge XT Effects (AU and VST3), the Swift and CLAP examples and QEngine.
- The Swift library has been run against Odin 2 (260 presets), Surge XT (2,933) and Surge XT Effects (277).
- Loading a preset, saving the plugin's state and restoring it in a fresh copy gives the same result. I checked this on Odin 2 and Surge XT.
- The C++ helper has been fuzz tested.
- pluginval passes on the Odin 2, Surge XT and Surge XT Effects builds.
- I surveyed the plugins installed on my Mac. Only my own reference plugins answered, and nothing else was mistaken for one. The results are in [`dev/probe/RESULTS.md`](dev/probe/RESULTS.md).

The two forks now use the latest helpers and pass `relaycheck` again. The loading, saving and pluginval checks above were run before that update.

## What hasn't

- No released plugin from another maker takes part.
- `policy`, `rights` and `hello.packs` are labels. The helpers send them, but no released host acts on them yet.
- `search` is a reserved name. Nothing uses it yet.
- I haven't tested other DAWs.
- Audio Unit v3 has only been tested with my own plugins.
- A host saving presets with `exportState` hasn't been tried.
- The JUCE patches have only been checked against two JUCE versions, and not since their last change.
- I haven't sent the JUCE change to the JUCE team.
- There are no signed releases.

To report a security problem, see [`SECURITY.md`](SECURITY.md).
