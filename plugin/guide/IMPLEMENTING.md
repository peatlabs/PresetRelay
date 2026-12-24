# Adding PresetRelay to your plugin

License: CC0 (public domain), like the spec.

This guide is for plugin makers, their developers and their coding assistants. Read it before the spec. The full rules are in [`spec/SPEC.md`](../../spec/SPEC.md), and "spec 3.1" means section 3.1 of that file.

Nothing here is required. Your plugin decides what to share, and each host decides what to do with it.

## 0. The idea

A host is a DAW, a preset librarian or an AI assistant. It sends your plugin a small request, such as `{"op":"list"}`. Your plugin sends back a small reply about its own presets.

The requests and replies are the same for every plugin format. There's also a plain file version that needs no code.

You never have to explain how your presets are stored or protected. **Your plugin reads its own data, so encrypted or packed presets are fine.**

## 1. What you write

You write one function. A request goes in as JSON, and a reply comes out as JSON. The rest is the connection for your plugin format, and there's code for that you can copy.

```
func handle(_ request: [String: Any]) -> [String: Any]            // Swift: plugin/sdk/swift/PresetRelay.swift (PresetRelayHandler)
std::string handleRequest(const std::string& requestJson);       // C++:   plugin/sdk/cpp/PresetRelay.h (presetrelay::Handler)
```

A request looks like `{"op":"...","v":1,...}`. A reply is one of these two:

- `{"ok":true,...}` when it worked.
- `{"ok":false,"error":{"code":"...","message":"..."}}` when it didn't.

Treat every request as untrusted. These are the rules:

- Accept at most 64 KiB in a request and send at most 16 MiB in a reply. An oversized request gets `bad_request`. An oversized reply becomes `failed`.
- Never run anything that arrives in a request.
- Never block the audio thread.
- Never let an error escape your function. Reply with `failed` instead.
- Ignore keys you don't recognize. Don't require `v`.

`PRCatalog` and `presetrelay::Catalog` check the size limits and catch errors for you. If you write your own handler, check the sizes yourself.

There are two main helpers:

- **Swift:** `plugin/sdk/swift/PresetRelay.swift`, for Audio Unit v3 extensions. Requests and replies are dictionaries.
- **C++:** `plugin/single/PresetRelay.hpp`, one header with nothing else to install. Requests and replies are JSON text.

The examples below use Swift.

The C++ file is built from the separate files in `plugin/sdk/cpp`, which you can copy instead. For Audio Units, define `PRESETRELAY_WITH_AU` in the Objective-C++ file that includes it. VST3 and CLAP each need one more header.

## 2. Choose how much to share (spec 3.1)

There are four levels:

1. **Catalog:** hosts can list your presets.
2. **Audition:** hosts can also ask you to load one.
3. **Insight:** hosts can also learn your parameter names.
4. **Open:** hosts can also get a preset's saved state.

The [level table](../README.md#choose-a-level) shows what each one takes. You pick one per plugin and can change it any time. Put PresetRelay behind a build flag or a setting, so you can ship it switched off.

A host finds out your level from your first reply, called `hello`. It has two parts:

- `access` is the highest level you share.
- `ops` is the exact list of requests you answer. This list is what counts.

Leave anything you don't offer out of `ops`, and answer `unsupported` if a host asks for it. Never answer `ok`. For example, leave out `collections` if you have none.

You don't need to know which host is asking. Hosts have to work with whatever level you pick.

### Limit how fast a host can load

At level 2 and above, set `limits.loadsPerMinute`. Enforce it inside your plugin, because you can't trust a host to limit itself. The helpers do this with `presetrelay::Throttle`.

- When a host goes over, answer `rate_limited` and include `retryAfterMs`, the time to wait.
- Only a load that happens counts against the limit. A refused request doesn't count. A load that fails or times out after it starts still counts.
- `referenceState` (section 6c) counts against the same limit.

## 2a. A list in a file, with no code

You can show hosts your preset list without touching your plugin. You add a file called `manifest.json`, and hosts read it without loading your plugin (spec 4.1). It works for any plugin format. It only lists presets, so a host can't load them from it.

1. Put your presets in a spreadsheet with these columns: `name`, `category`, `tags`, `creator`, `description` and `pack`. Only `name` is required.
   - Separate tags with `;`.
   - Write subcategories with a slash, such as `Bass/Sub`.
2. Save it as a CSV file.
3. Turn it into a manifest:
   ```
   python3 tools/manifest.py from-csv presets.csv manifest.json --name "My Synth" --id com.me.mysynth
   ```
4. Check it:
   ```
   python3 tools/manifest.py check manifest.json
   ```
5. Put the file where hosts look for it: `<your plugin bundle>/Contents/Resources/PresetRelay/manifest.json`.

Each preset gets an ID made from its category and name. Don't change IDs once you've published them. If you might rename presets, add an `id` column and set them yourself.

A few extras:

- A host also looks in `/Library/Application Support/PresetRelay/<bundle id>/`, and in the same folder for one user.
- You can add a `discovery.json` file next to the manifest, so hosts find you without loading anything (spec 3.3). It needs `relay`, `access` and `kind`. Without one, a host may never load your plugin to ask.
- [`manifest.example.json`](manifest.example.json) shows what a finished file looks like.

When you want hosts to load presets, move on to section 3.

## 3. The least you need for live loading

### Swift

Use `PRCatalog`. You tell it where your data is, and it answers every request.

```swift
let catalog = PRCatalog(name: "My Synth", id: "com.me.mysynth", access: .audition)   // ONE per process (a global/static)
catalog.records  = { cachedPresets }                       // [[String: Any]], each with "id" and "name" (+ categories, tags, pack, ...)
catalog.revision = { "\(catalogVersion)" }               // changes whenever anything a record holds changes, not only the ids
catalog.isReady  = { catalogIsBuilt }                     // false while you build: list/get answer busy
catalog.load     = { id in synth.select(id) ? .ok : .notFound }       // runs on the main thread; return only once the preset is in effect
catalog.current  = { (synth.currentID, synth.hasUnsavedEdits) }
// in your AUAudioUnit subclass: return PresetRelayChannel(handler: catalog) for PresetRelay.channelName (8.1)
```

It also handles long lists, the load limit, unsaved changes and slow loads for you. If you only want level 1, you only need `records`. To get to level 2, add `load` and `current` and set `access: .audition`.

When your plugin closes, call `catalog.shutdown()`. It only waits a few seconds for work that's still running. So check in your own functions that the plugin still exists before you touch it.

For a complete working example, see `dev/testplugin/v3/Ext.swift`.

### C++

`presetrelay::Catalog` works the same way. You give it your presets as JSON text and a few functions. You don't need a JSON library. The CLAP example uses it. One difference from Swift: C++ runs `load` on whatever thread asked. Set `runLoad` to move it to your window's thread (`hopWithTimeout` does this).

### C, Rust, Zig and others

Use the plain C files, `plugin/sdk/c/preset_relay.h` and `preset_relay.cpp`, plus `PresetRelay.h` and `PresetRelayCatalog.h` from `plugin/sdk/cpp`. You create a catalog with `pr_create`, hand it your presets with `pr_set_records_json`, and set your load function with `pr_set_load`. The header lists the rest.

### One catalog per plugin process

The helpers keep one list for all copies of your plugin in the same process. The current preset, `load` and the saved state marker belong to one copy, though. So if a DAW runs several copies in one process, they all report the same current preset. Hosts that load one copy at a time aren't affected.

### Which helper does what

| What it does | Swift `PRCatalog` | C++ `presetrelay::Catalog` | C (`pr_*`) |
|---|---|---|---|
| `hello`, `list`, `get`, long lists, `revision` | yes | yes | yes |
| `collections`, `collection` (only when you have some) | yes | yes | yes |
| `load`, with the load limit, unsaved changes and sign-in checks | yes | yes | yes |
| Tells your load function to show the preset (`reveal`) | `loadWithOptions` | `loadReveal` | `pr_set_load_reveal` |
| Your load function can refuse with `denied` | `PRLoadResult.denied` | `LoadOutcome::denied` | `PR_LOAD_DENIED` |
| `current` | yes | yes | yes |
| `entitled` (does the user own this pack?) | yes | yes | yes (`pr_set_entitled`) |
| `events` (tells hosts something changed) | yes (`PREventQueue`) | yes | yes (`pr_post_event`) |
| `referenceState` | yes | yes | yes |
| Answers `busy` while you're still getting ready | yes | yes | yes |
| Size limits and error catching | yes | yes | yes |
| `params`, `exportState` | you write it (`intercept`) | you write it, in front of `Catalog::handleRequest` | you write it, in front of `pr_handle` |
| `fieldDefs` | yes | not built in | not built in |
| `plugin.identity`, `plugin.accessibilityProfile` | not built in | not built in | not built in |
| `search` (reserved for later) | no | no | no |

You write `params`, `exportState`, `identity` and `accessibilityProfile` yourself. Until you add `params` or `exportState`, the helper answers `unsupported` and leaves them out of `ops`. If you add one, list it in `ops` in `hello` and raise your level, or hosts won't ask for it. To add `identity` or `accessibilityProfile`, edit the helper's `hello` reply before you send it.

### Writing it yourself

If you'd rather not use a helper, level 1 is three requests.

**1. `hello`** says who you are:

```
{"ok":true,"relay":1,"plugin":{"name":"...","id":"..."},"access":"catalog","ops":["hello","list","get"],"revision":"...","counts":{"presets":N}}
```

A host only counts you as taking part if the reply has `relay` as a whole number.

**2. `list`** returns your presets, a page at a time.

- Each preset needs only `id` and `name`. Add whatever else you have, such as `categories`, `tags`, `pack`, `creator` and `description`. The full list of fields is in spec 5.2.
- A preview clip goes in `preview.audio` and must be an `https` link.
- Every `list` reply includes `revision`, the same value as in `hello`. Change it whenever your list changes.
- If there are more presets, include `next`. The host sends it back as `cursor` to get the next page. Leave `next` off the last page.
- If a `cursor` is one you didn't give out, or your list has changed since, answer `bad_request`. For a changed list, use the message `stale_cursor`. Never restart from the first page.
- A host may ask for a page size with `limit`. Cap it at your `limits.pageMax`. A `limit` below 1 or not a whole number is `bad_request`.

**3. `get`** returns one full preset by its `id`.

That's a working level 1 plugin. Section 9 shows how to test it.

## 4. Choosing IDs, and other things that depend on how you store presets

This is the part that's specific to your plugin.

### IDs

An ID is the name a host remembers so it can ask for the same preset later. The rules are:

- It MUST be UTF-8, from 1 to 512 bytes.
- It MUST NOT contain control characters. Line separators, direction marks and invisible characters are refused too.
- It MUST stay the same for as long as your `idStability` says. By default that means across restarts, updates and computers.
- The same rules apply to collection IDs and pack IDs.

A host saves your IDs. If they change when you rebuild a cache, the user's saved lists break without any warning. So build each ID from what the preset *is*, never from its row number in a cache. IDs that look like paths work well, such as `factory/<bank>/<number>`, `card/<cardname>/<number>` or `user/<bank>/<number>`.

`hello.idStability` is `permanent` (the default), `per-install` or `session`. Start simple and be honest about your IDs.

### Loading

- Load the preset on the same thread your plugin normally uses to change presets. Never use the audio thread.
- Answer `ok` only after the preset is really in place. If you can't, answer `busy`. A host checks your answer with `current`, and may read your saved state.
- `reveal:true` means "also show this preset in your own window." The helpers pass it to your load function.

The helpers check what they can before they call you, in this order:

1. `bad_request`
2. `not_found`
3. `needs_authorization`, based on the sign-in status you report
4. `unsaved`, when `current` says there are unsaved edits
5. `rate_limited`

Your load function answers the rest: `not_available`, `not_entitled`, `denied`, `busy` or `failed`. This means a preset the user doesn't own can get `unsaved` or `rate_limited` first. That's allowed (spec 6.4). A refused request doesn't count against the load limit. A load that fails or times out after it starts still counts. The Swift helper also answers `not_available` by itself for a preset marked `available:false`.

### Never throw away the user's work

Say `modified:true` in `current` when loading another preset would lose unsaved edits. You should then refuse a `load` that doesn't include `discardEdits:true`, and answer `unsaved`. A host should use its own copy of your plugin for listening, but this protects the user either way.

### Slow loads

Some loads take a while, such as streaming samples or reading a big card. In that case, set `limits.loadMode:"async"` in `hello`. A `load` with `async:true` then answers `{ok:true,pending:true}` right away. When it finishes, a `loaded` or `loadFailed` event shows up in `events`. The helpers add it for you (turn this on with `supportsAsyncLoad`, which the C layer doesn't have). If you write it yourself, add the event yourself. Without this setting, `load` just waits until the preset is ready. In Swift, `PREventQueue` keeps track of the events for you.

### Revision

`revision` is a string that changes whenever your list changes. That includes a new card, an edited user bank, a renamed preset or a finished cache. It covers anything `list`, `get`, `collections`, `collection` or `hello.packs` returns.

Hosts use it to avoid reading everything again. A hash of your preset details works well. A hash of only the IDs does not.

### Paid or private presets

If some of your content is paid or private, have `current` return `rights` (`{level, pack}`) for the loaded preset. Do this even when the user picked it in your own window, and keep doing it after edits. A host uses this to keep the preset's settings away from outside services. It can still find and describe the preset (spec 7.1).

In the helpers, this is:

- C++: `CurrentPreset{id, modified, rightsJson}`
- Swift: `catalog.currentRights = { ["level": "restricted", "pack": "my-pack"] }`
- C: `pr_set_current_rights_json(catalog, "{...}")`

If *all* your content is protected, one `policy` block in `hello` is enough (spec 3.4). `relaycheck` makes sure `current` and the preset list agree.

### Presets that don't stand alone

Sometimes your saved state only points at content, such as a card name or a file path. Say so on the preset: `state:{portability:"reference", requires:[{kind:"file",name:"...",hash:"..."}]}`. A host then knows a patch saved from it won't work on a computer that lacks that content. `self-contained` means the state holds the whole preset, which is even better.

### No full file paths

If you include `location.uri`, make it relative to your content folder, such as `factory/Basses/Attacky.fxp`. A full path like `/Users/<name>/...` gives away the user's account name. `relaycheck` fails a plugin that does this.

### Presets that can't play, or are offline

Leave out presets that can't play on this computer, such as one that needs a missing sound card. If you want users to see it anyway, mark it `available:false` and answer `load` with `not_available`. A host should never offer a preset that would play with part of it missing.

A library on an unplugged drive or network share, or one that isn't installed, is different. Keep its presets in the list as `available:false`, so they don't vanish and reappear, and answer `load` with `not_available`. You can add `unavailableReason`, a short note for the user such as "volume offline". The rules for it are:

- At most 200 characters.
- Only with `available:false`.
- No file paths, keys or account names.

A host shows it next to the preset (spec 5.2.1).

### Presets made of other presets

For multis, performances, mixes and kits, use `kind:"composite"` and list the parts in `uses`. `exportState` may also return `parts`.

### While you're still building your list

If you're still indexing, send `building:true` in `hello` with a `revision` that differs from the final one. Answer `busy` to everything except `hello` and `events`. When you're done, drop `building` and give `revision` its final value.

The progress belongs to that copy of your plugin, so a new copy starts over. A host keeps the same copy and asks `hello` every 1 or 2 seconds, for up to about a minute.

## 5. Patterns by how you store presets

Find the one that matches yours. A plugin can mix them in one list, using `origin` and `pack` to tell them apart.

### A. Presets built into the plugin (Odin 2 works this way)

- **IDs:** use the category and name. Use the table position if names repeat. Odin 2 uses `factory/<category>/<name>`.
- **`list`:** you can answer it from a table.
- **`load`:** use your normal preset loading.
- **`revision`:** changes only when you ship a new version.

### B. Presets as files on disk (Surge XT works this way)

- **IDs:** use the path below your content folder, so they survive moving the folder.
- **`list`:** read your index or the folders. Do it in the background and answer `busy` until you have something.
- **`load`:** hand the file path to your normal loading.
- **`revision`:** changes when your index changes.

### C. A ROM image and sound cards (hardware emulators)

- **IDs:** presets live inside a ROM or card image, in the hardware's own bank and program layout. That layout is your ID, plus something that says which image it came from: `rom/<romid>/<bank>/<program>` or `card/<cardid>/<bank>/<program>`. Pick an image ID that survives renaming the file, such as a hash of the image or a version string stored in it.
- **Your cache:** hosts never see it. Build IDs from the image itself, not cache row numbers. Then you can rebuild the cache without breaking saved IDs.
- **`revision`:** include a hash of each image. Rebuilding the cache then only changes `revision` if the contents changed.
- **Names and categories:** use what the hardware stores. If there are no categories, leave them out. A list of names and numbers is still useful.
- **`pack`:** one pack per image, such as `{"id":"rom-v1.04","name":"QS ROM v1.04"}`. Hosts group by pack, and `rights` attach to packs. A commercial card is `restricted` (section 7).
- **`load`:** do what a program change does in your emulator, on the thread that normally handles it. Answer `ok` when the preset is actually playable. `current` can return the last ID you loaded, plus `modified:true` if the user has edited it.
- **Nothing has to be unlocked:** only your plugin needs to read the files. If the image is encrypted or packed, you decode it anyway to make sound. Whether a host gets any of that data is your choice, set by your level.

### D. Banks the user saved

It doesn't matter if you write a card file or keep your own storage. It works the same way.

- **IDs:** `user/<bank id>/<number>`. Use something the user can't change by accident, not a name they can edit.
- **Origin:** mark them `origin:"user"`.
- If a user bank is a card file, treat it like pattern C.
- **`revision`:** include the date the file last changed, so hosts notice edits.
- **`events`:** you can send `catalogChanged` when the user saves something.

User banks belong to the user. Share them only if your users would expect it (spec 7).

## 6. Sharing the preset's data, if you choose to

You decide how much real data a host gets, by picking your level. Nothing has to be readable as a plain file, and you never have to share the data.

| What you want a host to be able to do | How | Level |
|---|---|---|
| See that a preset exists, with its name, bank and category | `list` and `get` | 1 |
| Play it | `load`. The host then plays notes and listens | 2 |
| Know which controls exist and what they do | `params`, `controls` | 3 |
| Save the preset into its own library without playing it | `exportState` returns your saved state as base64, with a `stateKind` label | 4 |
| Read the preset's settings as data | Put them in the preset's `fields`, named `vendor.<you>.*` | 3 or 4 |

If your data is encrypted or in a private format, `exportState` is the answer. Your plugin decodes it, then hands out only what you choose.

A host that doesn't recognize your `stateKind` must not guess (spec 6.7 lists the ones in use). It loads the preset instead and asks your plugin for its state the normal way. For an Audio Unit, that's `fullState`. I checked this on Odin 2 and Surge XT. Restoring the saved state in a fresh copy left no settings different.

So decide this on purpose:

- **Level 1 or 2:** a host learns about your presets and can play them. It gets no preset data from you, apart from what it can read from your state after a `load`.
- **Level 4:** you hand over the state yourself. Use `policy` and `rights` to say what you allow (spec 3.4). These are polite requests, not protection.

## 6b. If your plugin needs a sign-in (optional)

Some plugins stop making sound until the user signs in again, for example when a license expires. Don't load a silent or demo preset for a host. Answer `load` and `exportState` like this:

```
{"ok":false,"error":{"code":"needs_authorization","reason":"expired"}}
```

- `reason` is optional. It's one of `expired`, `not_activated`, `offline`, `revoked` or `other`.
- Never put a key, serial number or account name in the answer.
- If the request had `reveal:true`, also bring your window forward.

When the user signs in, post `{"type":"authorizationChanged","state":"ok"}` to the `events` of **every** copy of your plugin. A host often asks from a hidden copy of its own, not the one where the user signed in.

Also report your sign-in status in `hello` and `current`: `authorization:{"state":"needed","reason":"expired"}`. The state is `ok`, `needed` or `limited`. A host that starts a new copy later never saw the event, so it reads it from there. The helpers call this `authorization` (Swift), `authorizationJson` (C++) and `pr_set_authorization_json` (C).

A demo or trial that still plays is not `needed`. Report `{"state":"limited","reason":"trial"}` (`reason` is `trial` or `demo`, and optional) and let `load` work. A host marks the presets as limited. It doesn't treat this as an error.

Listing presets keeps working the whole time. To refuse in the helpers, use `LoadOutcome::needsAuthorization("expired")` (C++), `.needsAuthorization(reason: "expired")` (Swift) or `PR_LOAD_NEEDS_AUTHORIZATION` with the reason in `message` (C). See spec 6.9.

## 6c. Optional: let a host's saved patch point at your preset

### `referenceState` (level 2)

Some plugins keep presets in big or encrypted libraries, and you may not want to hand over the full state. `referenceState` is a smaller option. For a preset ID, you return a tiny pointer that your own plugin understands. When the host restores it, your plugin loads that preset from your own library.

- It's base64, at most 8192 characters.
- It MUST NOT contain the preset, samples or anything decrypted.
- It must not change which preset is loaded.
- It can fail with the same errors as `load`, such as `not_entitled`.
- `capture: deny` doesn't block it. Answer `denied` if you don't want to give even the pointer.

A host saves it in its patch or project. Restoring it uses your normal state loading. The helpers need one function for it: `Catalog::referenceState` (C++), `PRCatalog.referenceState` (Swift) or `pr_set_reference_state` (C). The Odin 2 fork is an example, and `dev/testhost/referencetest.swift` tests it.

### Players that host other makers' libraries

This is for samplers and instrument hosts that load libraries from many makers. `pack` names the library, and you state its rights and policy once in `hello.packs` (spec Appendix E.2).

- Report the **content owner's** `rights`, `terms` and `acquire`. Use your own only for content you own. If the owner hasn't said, leave `rights` out. Don't make something up.
- An ID must not contain a full path or the user's home folder. Use a path inside the library, or a made-up ID that never changes.
- `revision` MUST change when a library is added or removed.
- List libraries that are missing, unlicensed or offline with `available:false` and an `unavailableReason`.

### A searchable window

A host can sometimes use your window directly. This works if you have a search box titled `Search`, results titled with the exact preset name that load when pressed, and a way back to the browser. The search box must also accept text set by the host, and the results must update to match. If so, say `plugin.accessibilityProfile:1` in `hello` (spec Appendix E.3, and `docs/ACCESSIBILITY-PROFILE.md`). It helps blind users too.

## 6d. Optional: note the loaded preset in saved state (draft)

A host can't always ask which preset is loaded, but it can read your saved state. For an Audio Unit, you can add one key to `fullState` called `PresetRelay`. It holds `{"relay":1,"id":"<catalog id>"}`, and optionally `modified` (spec Appendix E.4).

The rules are:

- Don't write `revision`. It changes whenever your list changes, so your saved state would change even though the preset didn't. Hosts look up the preset by `id`.
- Write it only when you know the loaded preset is in your list, and your `idStability` is `permanent` or `per-install`.
- Keep it under 1 KiB.
- Update it only when the loaded preset changes.
- Say `modified:true` only if you track edits.
- Remove it when you don't know what's loaded.
- When you restore a state, drop the old key and write a new one from what you actually loaded.
- It must not change how you load your own state.

Put it in whatever the DAW saves. For Audio Unit v2, that's the `ClassInfo` property. For v3, it's `fullState` and `fullStateForDocument`. JUCE builds that itself, so JUCE plugins need the patch in `plugin/sdk/juce/` and `PRESETRELAY_JUCE_HOOK=1`. The patch covers Audio Unit v2, not v3.

### Using the helpers

With a `Catalog` that offers `current` (level 2 or higher) and the patched JUCE Audio Unit v2 wrapper, there's nothing to write. Otherwise, including Swift and Audio Unit v3, add the key to your saved state yourself. `Catalog::stateMarkerJson()` builds the key from what `current` reports, and the patched wrapper saves it.

It leaves the key out when:

- `idStability` is `session`.
- You don't offer `current`, or it has no ID.
- The ID isn't in your list.
- A load is running, or your list isn't ready.

`CatalogConfig::stateMarker = false` turns it off. `CatalogConfig::markerRevision` (Swift: `PRCatalog.markerRevision`) adds `revision`, and it's off by default.

Three things to know:

- `current` runs on whatever thread saves state. It must be safe on any thread and must not wait.
- If you don't track edits, set `CurrentPreset::modifiedKnown = false`. This leaves out `modified`.
- After you restore a state, make `current` report what you really loaded, or nothing.

Without the helpers, override `Handler::stateMarkerJson()` and call `presetrelay::markerToCF()` in your own state code. In your own code, ignore the key when you restore a state. The JUCE patch already does (`plugin/sdk/juce/README.md`).

### Testing it

`build/relaycheck <plugin>.component` checks the key. It reads your state, checks the key's contents, and after its own loads it expects the ID to match `current`. A plugin without the key is skipped. `make marker-test` also tries restoring states with the key missing, broken or wrong. It tests Odin 2 unless you name your own: `make marker-test MARKER_ARGS="aumu <subtype> <manufacturer>"`.

### Showing the preset's name (spec Appendix E.5)

You SHOULD also report the loaded preset's name in the normal place for your format. A host running an Audio Unit v2 plugin in a separate process can't ask `current`, but it can read this:

- **Audio Unit v2:** `kAudioUnitProperty_PresentPreset`, and the `name` key in the saved state.
- **JUCE:** `getCurrentProgram` and `getProgramName`.
- **Audio Unit v3:** `currentPreset`.

Offer only that one entry, not a whole program list, and leave your factory preset list alone. The name is at most 128 bytes. It can stay after an edit. When you don't know what's loaded, report your usual default.

With the helpers, override `Handler::currentPresetName()` or use `Catalog::currentPresetName()`. In Swift, it's `PRCatalog.currentPresetName()`, and `PRCatalog.stateMarker()` gives you the key. The JUCE patches copy the name for you. `relaycheck` only prints a note if the name is missing.

Don't do any of this for VST3 or CLAP yet. Their saved state is a single block of data with no safe place to add to it. Changing it could stop older versions of your plugin from opening newer projects.

## 6e. Stay quiet when loaded just to answer

A host may load your plugin without its window, only to list your presets. When that happens:

- Don't write user files, such as preferences, caches or logs.
- Don't show windows or alerts.
- Don't contact any server, including license checks, update checks and usage tracking.
- If you need a sign-in, answer `needs_authorization` (section 6b) instead of showing a dialog.
- If you have to save a file, write a new one and rename it over the old one. Never delete the old file first. A host can shut your plugin down at any moment, and that would leave the user with nothing.

If loading your plugin always does something you can't turn off, ship a manifest and a discovery file (spec 3.3 and 4.1). Then a host never has to load it to list your presets. `host/guide/HOSTING.md` section 1 explains how a host shuts its helper down.

## 6f. What PresetRelay adds, and what it doesn't

PresetRelay doesn't protect anything your saved state doesn't already protect. A host that loads your plugin can read its state with or without PresetRelay. `rights` and `policy` are requests that honest hosts follow.

What it does add is a clean way to say no (`denied`, `not_entitled`, `rate_limited`), and a smaller option than handing over state (`referenceState`). See `docs/SECURITY-MODEL.md`.

If your presets are paid content, these help, strongest first:

1. **Save only a small reference in your state.** Your plugin checks the license when it restores it. A copied state is then useless without the content and license.
2. **Answer `exportState` with `denied`** and set `capture: deny`. Offer `referenceState` (6c) instead.
3. **Always set `loadsPerMinute`** (spec 3.2), so nobody can step through your whole list quickly.
4. **Know the limit.** Only honest hosts follow rights and policy, and your plugin can't tell who's asking.

Some plugins already save every setting of a preset in their normal state. Any host can read that, with or without PresetRelay, and PresetRelay can't close it. If that worries you, change what your state holds (point 1).

### What hosts that don't use PresetRelay see

They won't notice it. Your plugin only answers when a host asks on purpose, using names that belong to PresetRelay.

There are two optional parts that any host can see:

| Part | What a host sees | Why you'd add it |
|---|---|---|
| Preset name (spec Appendix E.5) | The loaded preset's name in the normal current preset field | So hosts that show preset names get the right one |
| State marker (spec Appendix E.4, Audio Unit only) | One extra `PresetRelay` key in saved state, holding the preset's ID | So a host can tell which preset a saved project used |

The helpers also add a little overhead: a lock, and a background thread if you load presets asynchronously.

## 6g. If your plugin checks which host loaded it

Some plugins only load inside certain apps. A host often asks through a small helper program with its own name. Your plugin then refuses, and it never gets asked. You have two choices:

- **Let the helper in when it only needs answers** (section 6e). A helper makes no sound, but at level 2 it can load a preset and read your state. If your check is about compatibility, let it in. If it protects content, don't rely on the check. Protect the content in your state, as in section 6f.
- **Ship a manifest and a discovery file** (spec 3.3 and 4.1), so a host never has to load your plugin to list its presets.

A host never pretends to be another app to get past your check (spec 8, `host/guide/HOSTING.md`).

## 6h. Presets that can't play, and loading without audio

- If you know a preset crashes your plugin or can't play on this computer, list it as `available:false` with an `unavailableReason`. Answer `load` with `not_available` (spec 5.2.1).
- A preset that needs a device but still plays in a simpler way stays `available:true`. Name the device in `state.requires` with `kind:"hardware"` (spec 5.2.3).
- `load` must not wait for audio to run. There may be no audio thread at all, and a host's helper may load before audio is set up (spec 6.1). Apply the preset right away and answer when it's in place.
- If your plugin is slow to start, give `startupMs` in your discovery file or manifest (spec 3.3).

## 6i. Format wrappers

A wrapper makes a plugin of one format act as another, such as a CLAP plugin as an Audio Unit, or wraps one of the same format. Hosts can't reach the plugin inside unless the wrapper passes PresetRelay requests through, in both directions:

- **Audio Unit v2:** the property `1346457454`
- **Audio Unit v3:** the message channel `presetrelay.v1`
- **VST3:** `IPresetRelay`
- **CLAP:** the extension `presetrelay/1`

The wrapper answers `hello` with the inner plugin's identity (`plugin.identity`), not its own. A wrapper that can't pass requests through ships the inner plugin's manifest instead (spec 4.1). If you make a wrapper, adding this once covers every plugin you wrap.

## 7. Rights and policy (optional)

```
"rights": { "level": "free | restricted | private", "pack": "pack id", "terms": "https uri", "acquire": "https uri" }
```

- `acquire` is where a user can get or unlock the preset. A host shows it when it refuses with `not_entitled`.
- `restricted` presets can be listed. A host asks `entitled` to find out whether the user owns the pack. The answer stays on their computer.
- No `rights` at all means you haven't said. A host won't claim or block anything.
- A `policy` block says what you allow: analysis, AI use, training, capture, sharing and making audio with it.
- Set `policy` for the whole plugin, a pack in `hello.packs` or a single preset. Set `rights` on a pack or a preset. The most specific one wins.
- Spec 7.2 lists what a host assumes for `restricted` and `private` presets when you leave something out.

These are signals for well-behaved hosts. They don't create any legal obligation. See `docs/SECURITY-MODEL.md`.

## 7a. Locked and paid presets

Your own licensing is what protects paid content. PresetRelay just makes hosts see it clearly. In order of importance:

1. **Decide what a host may see.** You can list a locked preset with a store link, which is good for sales. You can list only its name. Or you can leave it out. All three are fine.
2. **Label it.** Add `rights` to the preset or to its pack:
   ```json
   { "id": "pack:vintage-brass/12", "name": "Fanfare",
     "pack": { "id": "vintage-brass", "name": "Vintage Brass" },
     "origin": "pack",
     "rights": { "level": "restricted", "pack": "vintage-brass", "terms": "https://example.com/vintage-brass/terms", "acquire": "https://example.com/vintage-brass/buy" } }
   ```
   The levels are:
   - `free` means anyone may use and share it.
   - `restricted` means only owners of the pack may use it.
   - `private` means it shouldn't be shared at all.
   - No `rights` means you haven't said.
3. **Answer `entitled` yourself.** A host asks whether the user owns a pack. Answer `owned`, `not_owned` or `unknown` from what your plugin already knows. Don't call a server to find out, and don't let the host tell you.
4. **Refuse where content would leave.** Check ownership in your own code, not just in a label. A `load` of an unowned preset answers like this:
   `{"ok":false,"error":{"code":"not_entitled","message":"You don't own the pack \"Vintage Brass\"."}}`
   The helpers have a `NotEntitled` result for this. `exportState` returns no state for an unowned preset. Make `get` return only the name, category and store link, since the helpers return your whole record. If you offer `preview.audio`, use a clip you're happy to give away.
5. **Think twice about level 4.** Refuse unowned presets with `not_entitled`. If your terms forbid copying a preset, answer `denied`, even for owners.
6. **Say what you allow.** Add a `policy` block for the whole plugin, a pack or one preset:
   ```json
   "policy": { "analysis": "ask", "ai": "ask", "training": "deny", "capture": "deny", "share": "deny" }
   ```
   Each one is `allow`, `ask` or `deny`, except `training` and `capture`, which are only `allow` or `deny`. The settings are:
   - `analysis`: studying the preset.
   - `ai`: showing it to AI services.
   - `training`: training AI models on it.
   - `capture`: saving its state.
   - `share`: passing patches made from it to other people.
   - `render`: audio made with it that leaves the user's computer. Previews and measurements that stay there count as `analysis`.
7. **Limit how fast a host can load.** Set `limits.loadsPerMinute` and enforce it. 10 is a good default. At that rate a 3,000 preset library takes about five hours.
8. **Ship it switched off.** Put PresetRelay behind a build flag or a setting. Turn it on when you're ready.

This won't stop a determined owner from recording audio from your plugin. No plugin can. It does mean an honest host does the right thing, and a dishonest one only gets what you chose to give.

## 8. How the request reaches your plugin

The requests are the same everywhere. You only pick the way in that your plugin format has. The spec calls it a doorway.

| Your plugin | Way in | Notes |
|---|---|---|
| Audio Unit v3 (app extension) | `AUAudioUnit.messageChannel(for: "presetrelay.v1")` | No framework patch. See 8.1. |
| Audio Unit v2 | Custom property `1346457454` | Only works inside the host's own process. JUCE needs `plugin/sdk/juce/*-au-hook.patch` and `PRESETRELAY_JUCE_HOOK=1`. |
| VST3 | A custom interface through `queryInterface` on the edit controller | Tested on Surge XT (spec 4.4). Use `plugin/sdk/vst3/PresetRelay_VST3.h`. JUCE 7 and later need no patch (`VST3ClientExtensions::queryIEditController`). |
| CLAP | The extension `presetrelay/1` | Tested with a test plugin (spec 4.5). Use `plugin/sdk/clap/preset_relay.h`. `clap-juce-extensions` can't add it yet. |
| Any format, no code | A `manifest.json` file | Level 1. A host reads it without loading your plugin (spec 4.1). |

**Finding your plugin without loading it** (spec 3.3): add a `PresetRelay/discovery.json` file or an `Info.plist` key. A host then doesn't have to load every plugin to ask. Without it, a host may never load yours to ask.

### 8.1 Audio Unit v3 in Swift (tested)

Copy `plugin/sdk/swift/PresetRelay.swift` into your extension. It only needs Foundation and AudioToolbox. It gives you:

- The access levels and the load limit (`PRThrottle`).
- Error replies (`prError`).
- Paging (`prPage`), an event queue (`PREventQueue`) and revision builders (`prRevision`, `prFileStamp`).
- A main thread helper (`prRunOnMain`).
- `PresetRelayChannel`, which checks each request against your level before your code sees it.

Use `PRCatalog` (section 3), or write your own class:

```swift
final class MyHandler: PresetRelayHandler {
    let access: PRAccess = .audition
    func handle(_ r: [String: Any]) -> [String: Any] {
        switch r["op"] as? String ?? "" {
        case "hello": return ["ok": true, "relay": 1, "plugin": ["name": "...", "id": "..."], "access": access.name,
                              "ops": ["hello", "list", "get", "load", "current"], "revision": "1", "counts": ["presets": n]]
        case "list":
            let p = prPage(allPresets, request: r, revision: "1")   // allPresets: [[String: Any]]
            if let error = p.error { return error }
            var reply: [String: Any] = ["ok": true, "presets": p.items, "revision": "1"]
            if let next = p.next { reply["next"] = next }
            return reply
        // get, load, current ...
        default:      return prError("unsupported", "not implemented")
        }
    }
}
```

Then add this to your `AUAudioUnit` subclass:

```swift
public override func messageChannel(for channelName: String) -> any AUMessageChannel {
    channelName == PresetRelay.channelName ? PresetRelayChannel(handler: handler) : super.messageChannel(for: channelName)
}
```

A full working example is in `dev/testplugin/v3/Ext.swift`, and `hosttest3.swift` next to it tests it. Build it with `dev/testplugin/v3/build.sh`.

Rules for your Swift code:

- **Use only simple values in replies:** `String`, `Int`, `Double`, `Bool`, `Array`, `Dictionary`, `Data` and `Date`. A `nil`, `NSNull` or your own class makes the whole reply fail. Leave empty fields out.
- **`handle` can run on several threads at once.** Protect shared data with a lock. Never make the audio thread wait because of a request.
- **Load presets the same way your own window does,** on the same thread. Reply after the preset is in place, or answer `busy`.
- **You don't need to split replies, but keep each under 16 MiB.** That's the spec's limit. The channel itself carried 256 MB in under 100 ms when I measured it.
- **Share one load limit across your whole plugin.** The limit lives in memory, so it starts over when a host restarts its helper.
- **If loading must happen on the main thread, use `prRunOnMain`.** It gives up after a timeout (answer `busy` if it returns nil), and it avoids a freeze when the request arrives on the main thread.
- **Reply within `limits.timeoutMs`** (at most 60 seconds). Only answer `presetrelay.v1`.

In Objective-C++, the idea is the same. Write a class that adopts `AUMessageChannel` and return it from `-messageChannelFor:`. `plugin/sdk/cpp/PresetRelay_AU.h` converts between dictionaries and JSON.

### 8.2 Notes from testing each format

The rules are in spec 4.2 to 4.5. These are the findings behind them.

**Audio Unit v2**

- The property number 1346457454 is random, and I checked it doesn't clash (`dev/probe/RESULTS.md`).
- One installed plugin (sforzando) says yes to every property number. So only a real `hello` reply with a whole number `relay` proves a plugin takes part. In my full check, that gave no false matches.
- A plugin that loads on the main thread, like Odin 2, needs the host's main loop running. Otherwise the load freezes (`dev/testhost/runlooptest.swift`).
- JUCE has no built-in place to add this. A short patch to its Audio Unit wrapper does it, with versions for JUCE 6 and 8. The patch is under JUCE's license. Built-in JUCE support would help adoption the most.

**Audio Unit v3**

- A real extension answers both inside the host and in its own process.
- I haven't tested a released Audio Unit v3 plugin from another maker.
- A v3 plugin doesn't offer the v2 property.

**VST3**

- I measured 152 instruments. 57 have program lists, but all of them are placeholders like `Program 001`.
- With JUCE 7 or later (checked in 8.0), override `VST3ClientExtensions::queryIEditController`. Surge XT's fork does this in `SurgeRelayVST3.cpp`.
- `dev/testhost/vst3check.cpp` tests a VST3 plugin, including reading 2,933 presets.

**CLAP**

- `dev/testplugin/clap/PRTestCLAP.cpp` is a complete plugin using `presetrelay::Catalog`, and it passes `relaycheck`. Surge XT's CLAP build works too.
- `clap-juce-extensions` can't add custom extensions yet. The Surge fork has a small patch for it (`patches/clap-juce-extensions-extension-hook.patch`, about 15 lines).

**Audition hints**

These tell a host how to play a preset so it can judge it:

- `arranger` means the plugin plays patterns from chords, like guitar or drum players. A host holds a chord.
- `range` matters for solo instruments. A bansuri is silent below about G5, so a low note sounds broken.
- `loadMs` matters for sample players. Notes sent before the samples load are silent.

**Controls**

A control that a held note can't show, like release time, should still be listed. A host just has a harder time checking it by ear. A fixed pitch bend amount can go in a `vendor.*` field.

**Saving state**

- Loading a preset and then reading `fullState` worked on Odin 2 and Surge XT. Restoring it left 0 of 258 and 0 of 775 settings different.
- In JUCE plugins, only `jucePluginState` changes between presets.

**State kinds in use**

- `juce.setStateInformation/surge-fxp` (Surge XT fork): a Surge patch file that the plugin's `setStateInformation` accepts. A host puts it in `jucePluginState`.
- `au.fullState/juce-getStateInformation` (Odin 2 fork): the bytes from JUCE's `getStateInformation`, restored the same way.
- `odin2.presetrelay.ref/1` (Odin 2 fork, `referenceState`): a short pointer that only Odin 2 understands.

## 9. How to test it

One command does it. `build/relaycheck <plugin>` runs all the checks and prints PASS or FAIL for each. Build it with `plugin/relaycheck/build.sh`. It takes a `.vst3`, `.clap`, `.component`, or an app with an Audio Unit v3 extension. See `plugin/relaycheck/README.md`.

These are the main things it checks, if you want to do them by hand:

1. `hello` returns a whole number `relay`. Without it, hosts ignore you.
2. `list` pages to the end. The count matches `hello.counts.presets`, no ID repeats, every ID is 1 to 512 bytes with no control characters, and every page has the same `revision` as `hello`. A made-up cursor is `bad_request`.
3. `get` returns the right preset for a few IDs.
4. At level 2, load a preset and read your plugin's state. Load another and check the state changed. Load the first again and check it matches. This catches "said ok before it was ready."
5. At level 2, load faster than your limit and check you get `rate_limited` with `retryAfterMs`.
6. Restart the plugin and check the old IDs still work.

**Not on a Mac, or not using C++ or Swift?** `schema/protocol.schema.json` describes every request and reply. `python3 tools/vectors.py replay <your program>` runs a fixed test conversation (`test-vectors/dialogue.json`) against your code. Your program reads one JSON request per line and writes one reply per line, using `test-vectors/catalog.fixture.json`. `dev/testhost/vectors_cpp.cpp` and `vectors_swift.swift` are small examples. `vectors.py validate-log` checks saved replies against the schema.

## 9a. Using the helpers safely

Copy the helpers into your project. Don't download them during your build. That way you know exactly what ships.

1. **Copy from a fixed point.** There are no releases yet, so note the commit you copied from.
2. **Run the name check.** `tools/check-helpers.sh <your copy>` fails if the code calls certain network, process or file functions. It only looks for names, so it can miss things. It doesn't replace reading the code.
3. **Pin your copy.** `python3 tools/pin-helpers.py pin <files>` writes `PRESETRELAY_PINS.txt`. Commit it with the files.
4. **Fail the build if they change.** Run `python3 tools/pin-helpers.py verify` in your build.
5. **Read every upgrade.** The Swift helper is about 1,100 lines. The C++ helper is about 1,800, plus 600 for the C layer. Watch for network calls, file writes, environment reads, big encoded blobs, or code that runs at load time.
6. **Keep the decisions yours.** Ownership, rights and limits belong in your own `load`, `entitled` and `current` callbacks.
7. **Run `relaycheck`** after any upgrade.

### The kill switch

Every helper can be switched off. While it's off, every request gets `unsupported` with no `relay` key, so hosts see that you aren't taking part.

```cpp
// C++     catalog.setEnabled(userSettingEnabled && PRESETRELAY_BUILD_ENABLED);
// Swift   catalog.isEnabled = userSettingEnabled
// C       pr_set_enabled(catalog, userSettingEnabled);
```

If you write the connection yourself, have it return the format's usual "not supported" answer when switched off.

## 10. What a host can and can't assume about you

A host must treat everything you send as untrusted. It limits the size, asks from a helper it can throw away, and respects `busy` and `rate_limited`. It can't force you to share more than you chose, and it learns nothing about how you store presets.

That's the point of keeping PresetRelay small. You can add it to a plugin **whose insides the host knows nothing about**.

## 11. Open to better ideas

This is a draft. You might need a field, a request or a level that isn't here. In the meantime, you can add your own information under `fields`, or use names that start with `vendor.` (spec 5.4 and 12).

Please tell the project what you need. If this guide and the spec disagree, the spec is right. Please report that too.

## 12. A worked example: a hardware emulator

QEngine is my emulator of the Alesis QS synths. It's an Audio Unit v3 written in Swift that runs in its own process. Presets have a bank and program number, and come from the built-in banks, card images and a user bank file. These choices are suggestions.

- **IDs** must survive cache rebuilds and renamed files.
  - Built-in presets: the firmware generation and program number (`rom/<generation>/preset1/<n>`).
  - Cards: a hash of the card image (`card/<content hash>/<n>`).
  - User presets: a permanent random ID (`user/<uuid>`). Never a slot number, because presets move.
- **Packs and rights:** one pack per built-in bank and per card. Commercial cards are `restricted`, with `pack` set. Answer `entitled` with "the file is on this computer." User presets have `origin:"user"` and no rights.
- **`revision`:** a hash of the card list, the card hashes, the bank files, the firmware ID and the date the user bank last changed.
- **One trap:** if `fullState` only stores a card's file name, a saved patch breaks on another computer. Store the card's hash, or better, the preset itself.
