# PresetRelay

An open, optional connector to allow better communication between audio plugins and hosts. Right now, most plugins don't send much to the host. CLAP offers preset discovery, but few plugins implement it. Audio Unit and VST3 carry almost no real preset metadata: in a survey of installed plugins, most list no presets at all, or only placeholder names such as "Untitled" or "Program 001".

Many plugins encrypt their presets, and they have good reasons to. The side effect is that a host can't simply read the files on your hard drive to build a preset list. PresetRelay lets the plugin hand over that list itself, while the files stay encrypted.

The first host to support this is [Patchdex](https://patchdex.app), my patch librarian app that works with Apple's Logic Pro and can act as a host to any instrument Audio Unit plugin. The current beta reads PresetRelay as an experimental source called "Plugin Libraries", which is off by default. Otherwise, it reads as much as it can from the user's hard drive without breaking any encryption. This limits what it can do as the user interacts with it. A plugin that uses PresetRelay would offer up preset lists and allow the host to read the list and load patches by ID easily, without breaking any encryption or getting access to proprietary data.

![A diagram of how PresetRelay works. A host sends requests through PresetRelay to the plugin, and the plugin replies with what it chooses to share. Encrypted preset files and samples stay inside the plugin.](docs/diagram.png)

## The Goal

**Better communication between hosts and plugins.**

In the end, this is a tool to help meet that goal. If you have an idea or implementation you think is better, or you want to take this and improve it, DO IT. I fully expect this code to be torn apart, analyzed and critiqued. My feelings won't get hurt if I read "this is implemented all wrong." In fact, I encourage it. Make the code better, create a better version, I don't care. Just get us to the goal.

**Full disclosure:** I used Claude Code to build this. I told it what I wanted and had it run audits. I had separate host and plugin sessions working alongside the main code session, so each side could guide it on what would work best. I asked it to keep things lean, clean and easy to implement. I grilled it on security, and I pushed it to come up with scenarios that could cause problems. But I did NOT code it myself. That matters, and I want to be upfront about it. It's also why I'm fully open to others making this better. What has actually been tested is listed in [`STATUS.md`](STATUS.md).

## A Work In Progress

On the host side, I continue to finish Patchdex. On the plugin side, forks of two open source plugins, Odin 2 and Surge XT, were created and tested. These are proof of concept and haven't been submitted back to their original projects yet. The forks are listed in [`STATUS.md`](STATUS.md). I also built an Alesis QS emulator (QEngine) that speaks PresetRelay, so I can test both sides of the relay.

**Current version:** 0.2 (draft). The spec can still change, and nothing has been released yet. Most of the tools run on macOS only for now. There is no AAX doorway yet, but the manifest file works with any plugin format. See [`STATUS.md`](STATUS.md) for what's built and tested, and [`CHANGELOG.md`](CHANGELOG.md) for what's changed.

## Where to start

- **Plugin developers:** start with [`plugin/README.md`](plugin/README.md). The simplest option is a JSON file that lists your presets, with no plugin code. The main decisions are preset IDs that won't change and your rights settings. If you want hosts to load presets live, copy one helper file into your project.
- **Host developers:** start with [`host/README.md`](host/README.md).

## What a host can and can't get

PresetRelay is optional. Each plugin decides what to share, and each host decides what to do with it. Plugins and hosts that don't use it keep working exactly as before.

A host only gets what the plugin chooses to give it. The plugin answers every request itself, based on its own license state and limits. The plugin can refuse presets the user doesn't own, using a check its maker writes.

PresetRelay is not DRM. The `rights` and `policy` fields ask hosts to play fair, but they can't enforce it. PresetRelay doesn't expose anything that a plugin doesn't already hand to any host.

For the full details, see [`docs/SECURITY-MODEL.md`](docs/SECURITY-MODEL.md). Plugin developers should also read [*What a host can and cannot get*](plugin/README.md#what-a-host-can-and-cannot-get) and [*Locked and paid presets*](plugin/README.md#locked-and-paid-presets-how-to-honor-them) in the plugin README. Host developers should read [*Limits and cleaning up text*](host/guide/HOSTING.md#4-limits-and-cleaning-up-text) in the host guide.

## Spec and shared files

- [`spec/SPEC.md`](spec/SPEC.md): the full draft. The first section is the whole protocol on one page, and [`docs/BACKGROUND.md`](docs/BACKGROUND.md) covers why this is needed.
- [`docs/PRIOR-ART.md`](docs/PRIOR-ART.md): related work
- [`schema/`](schema/): JSON Schema for every message and for the manifest
- [`test-vectors/`](test-vectors/): a sample catalog, a fixed message exchange, and valid and invalid examples. Any implementation can replay them with `tools/vectors.py`.
- [`docs/SECURITY-MODEL.md`](docs/SECURITY-MODEL.md): how PresetRelay guards against misuse
- [`STATUS.md`](STATUS.md): what's built and what's been verified
- `dev/probe/RESULTS.md`: test results from the format survey
- [`SECURITY.md`](SECURITY.md), [`CONTRIBUTING.md`](CONTRIBUTING.md) and [`CHANGELOG.md`](CHANGELOG.md)

## Repository map

| Folder | What's in it |
|---|---|
| `plugin/` | For plugin developers: `guide/`, `sdk/` (Swift, C++, plain C, VST3, CLAP and JUCE patches), `single/` (the helpers as one header), and `relaycheck/`, a conformance checker for macOS |
| `host/` | For host developers: `guide/` (hosting, including the placeholder rules), `swift/` (the Swift host library, `presetrelay-worker` and `presetrelay-scan`), `cpp/` (a single-header C++ host library), and `host/tools/placeholders.py` |
| `spec/`, `schema/`, `test-vectors/`, `docs/` | Shared: the spec, schemas, test material, security model and related work |
| `tools/` | Scripts for the whole repo: `vectors.py`, `manifest.py`, `clap-to-manifest`, `amalgamate.py`, `check-helpers.sh` and `pin-helpers.py` |
| `dev/` | For working on PresetRelay itself: test hosts, throwaway test plugins, the format survey and `test-plugins.sh` |

## Licenses

- Code (helpers, tools and test hosts): Apache-2.0. See `LICENSE`.
- Spec, schemas and docs: CC0, public domain. See `LICENSE-SPEC`.
- The JUCE patches in `plugin/sdk/juce/` come from JUCE and use JUCE's license, not this one. See `plugin/sdk/juce/README.md`.
- The plugin forks keep their own GPL licenses.

## In Closing

In the end, the point isn't to make sure everyone adopts PresetRelay. The point is to make things better for everyone. If this solution becomes the standard, great. If something else does the job, this project will be archived. As long as we get a solution, the goal will be met.
