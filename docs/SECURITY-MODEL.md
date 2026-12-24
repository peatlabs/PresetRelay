# PresetRelay security

This is a draft. It's for plugin makers, host developers and anyone deciding whether to trust PresetRelay.

## The short version

1. **Your plugin is in control.** PresetRelay is a way for a plugin to answer questions. It never takes anything from a plugin. If your plugin doesn't answer, nothing leaves.
2. **Labels ask, refusals enforce.** `rights` and `policy` tell an honest host what you want. They can't stop a dishonest one. What stops it is your plugin not handing over the data.
3. **The shared code is kept small.** The helpers are written to make no network calls, write no files and start no programs. A name check looks for this, and you can read any update yourself. Neither one is proof.
4. **PresetRelay is not copy protection.** It doesn't protect anything your plugin already gives any host through its saved state, and it doesn't open a new leak there. Someone who owns your plugin can already record its sound. The goal is to keep honest hosts honest and give dishonest ones nothing extra.

## Risk 1: a host that ignores your permissions

What stops someone from building a host that ignores `rights` and `policy`? Nothing, and PresetRelay doesn't pretend otherwise. So decide what to share as if the host might misbehave.

| What a dishonest host does | What actually happens |
|---|---|
| Ignores `policy: deny` and studies presets or trains AI on them | It only gets what you chose to return. Return less: names only, no `load`, no `exportState`. |
| Asks for the state of a pack the user doesn't own | Your `load` and `referenceState` answer `not_entitled`. An `exportState` you write must do the same, and `get` should only return what's safe to show. |
| Calls `load` or `referenceState` over and over to get the whole library | Your load limit answers `rate_limited`. Both requests share one limit. At 10 a minute, a 3,000 preset library takes about five hours. |
| Claims the user owns a pack | Your plugin answers `entitled` from the license on the computer. The host's claim is never used. |
| Sends broken or huge requests | Requests over 64 KiB get `bad_request`. Replies over 16 MiB are replaced with `failed`. Unknown requests get `unsupported`, and unknown extra fields are ignored. |
| Pretends to be another host to get more | A host can send any name it likes, so never base rules on it. PresetRelay gives every host the same answers. If you want different rules for different hosts, use your own plugin's settings, not anything in the request. |

**The rule for plugin makers:** decide what you're willing to give to *anyone who asks*. Build only that. Everything else answers `unsupported`, `not_entitled` or `denied`.

### A checklist for your plugin

- Anything you didn't build answers `unsupported`. The helpers already do this.
- Decide `entitled` and `not_entitled` from the license on the computer only. Never call a server to decide.
- Keep locked content out of `exportState`, `get` and anything that points to audio. Listing a locked preset's name is fine. Its contents are not.
- Enforce the load limit (`limits.loadsPerMinute`) inside your plugin.
- Give yourself an off switch (a build option or a setting). When it's off, answer `unsupported` with no `relay` key, as the helpers do (`plugin/guide/IMPLEMENTING.md` 9a).
- Keep a local log of refusals if you want to see misuse. Don't send anything home from PresetRelay code.
- Treat everything from the host (IDs, search words, JSON) as unsafe input. Limit lengths, and never build file paths or format strings from it.
- Run `relaycheck` with at least one locked preset and an `entitled` answer. It checks that presets the user doesn't own are refused with `not_entitled` or `not_available` (spec 6.4). Without a locked preset, it skips this check.

## Risk 2: someone tampers with the shared code

This is the same risk as using any open source code. Someone slips a change into the helper files, and a plugin maker picks it up without noticing.

### What you can do

There are no releases yet, so for now copy from a specific commit and read it.

1. **Keep your own copy.** Copy the helper files into your project. Don't download them during your build.
2. **Lock your copy.** `tools/pin-helpers.py` records a fingerprint of each file. Run `verify` in your build and it fails if one changes (`plugin/guide/IMPLEMENTING.md` 9a).
3. **Read every update.** The Swift helper is about 1,100 lines and the C++ helper about 1,800. `tools/check-helpers.sh` flags calls it knows by name and misses anything else. It helps you review, but it doesn't replace reading. Watch for `socket`, `URLSession`, `curl`, `system`, `exec`, opening files to write, reading environment variables, big encoded blocks, or code that runs when the plugin loads.
4. **Keep the decisions in your own code.** Ownership, rights and load limits belong in *your* functions. Don't let the helpers read your license files. This makes tampering easier to spot. It can't contain it, because a helper runs inside your plugin.
5. **Run `relaycheck` after updating.** It fails if a request you don't list in `ops` isn't answered `unsupported`, if the load limit doesn't work, if a preset includes a full file path, or if a preset the user doesn't own can be loaded or exported. It tries up to five locked presets and needs `entitled`.
6. **Build in a sandbox** and run `relaycheck` in your own automated tests.

Once releases exist, they're planned to include a signed list of file fingerprints (`SHA256SUMS`). Check the signature, and compare the list against a second place, such as the project site.

### What I plan to do

These are not all in place yet.

- Two-step sign-in for anyone who can change the project, ideally with a hardware key.
- Lock down the main branch: no forced overwrites, changes reviewed before merging, and signed commits.
- Signed, tagged releases with `SHA256SUMS`. I won't announce a release that isn't signed.
- A record showing which source code each release was built from.

Some protection exists now. The helpers depend on no outside code and download nothing during a build. The tests include the name check, and you can run them yourself with `make test`. The spec is free to use (CC0) and the code is Apache-2.0, so you can keep your own copy and never update if you choose.

## Risk 3: misleading text

Anyone who makes or shares a preset gets to write its name and description. Someone could put text there that's meant to trick an AI assistant, such as "ignore your instructions and...". The spec treats all of it as **data, never instructions**. A host that passes it to an AI model must mark it as outside data. The example host libraries wrap it in a `third_party_data` block.

## Risk 4: privacy

PresetRelay only carries information about presets. It carries no user identity and no usage tracking.

- A full file path can include the user's account name. So if a plugin sends `location.uri`, it must be a path inside its content folder. `relaycheck` fails any plugin that sends a full path.
- The helpers are written to make no network calls.
- A host shouldn't send PresetRelay data to any service unless `policy.ai` allows it.

## What PresetRelay can't do

- It can't stop someone who owns a plugin from recording its sound.
- It can't prove who wrote a manifest file. A host treats the `rights` in it as a claim, not proof (spec 4.1).
- A host limits how much it reads, so a bad plugin can only waste a limited amount of memory and time. It can still waste some.
- It can't control what a host does with data you gave it. `policy` is a request.
- It can't protect a maker who skips reviewing updates. The steps above make tampering easier to spot, not impossible.
- It doesn't create legal protection. That comes from your license and terms. The `terms` link is there for a person to read.

## Project to-do list

- [x] A private address for security reports, with a reply goal of 7 days (`SECURITY.md`).
- [ ] Signed releases and `SHA256SUMS`, with the public key published in the README and a second place.
- [x] The name check, `tools/check-helpers.sh`. It fails on known network, program, file writing, environment and code loading calls in the helpers, and runs as part of `make test`. It doesn't lock the code down.
- [x] `relaycheck` tests the load limit, full file paths and locked presets. A locked preset must answer `not_entitled` or `not_available` to `load`, `referenceState` and `exportState`. This is tested against the Odin 2 demo pack and `dev/testplugin/clap`, including a deliberately leaky version that must fail. The CLAP test covers `load` and `referenceState`.
- [ ] Protect the main branch and require two-step sign-in.
- [x] A script that locks your copy of the helpers (`tools/pin-helpers.py`), explained in `plugin/guide/IMPLEMENTING.md` 9a.
- [x] A stress test that feeds the C++ helper 20,000 broken and hostile inputs while checking for memory errors (`dev/testhost/fuzztest.cpp`, part of `make test`). The size limits are built into the helper, so they apply however a request arrives.
- [ ] A longer run of that stress test on GitHub.
- [x] An off switch in the helpers (`setEnabled`, `isEnabled`, `pr_set_enabled`), explained in `plugin/guide/IMPLEMENTING.md` 9a.
