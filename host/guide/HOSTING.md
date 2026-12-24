# Reading PresetRelay from a host

Licence: CC0. This guide is for people building hosts, such as DAWs, preset librarians and assistants. The exact rules are in `spec/SPEC.md` (section 8 for hosts, section 6 for requests). This page turns them into a working design, using the values the example host uses. If this page and the spec disagree, the spec is right.

## 1. Running plugins safely

A plugin you're only asking questions runs in a separate helper program. This covers scanning and reading preset lists. Plugins your host has already loaded keep running your usual way, and PresetRelay never sits in the audio path.

For a plugin you're already running, you can ask it directly (section 7). That only reads (`hello`, `current`, `events`), and so far it only works with Audio Units.

### One helper per plugin

The host starts a helper, the helper loads one plugin and answers requests, then it exits. A plugin that freezes or crashes only takes its helper with it, not your host. In my testing, asking about 120 plugins inside the app itself froze it.

### Talking to the helper

The host and helper send each other one JSON object per line, through the helper's standard input and output. The helper writes a "ready" line once the plugin is loaded. Start your timeout clock after that line.

| Line | Direction | What it looks like |
|---|---|---|
| Ready | helper to host | `{"ready":true,"plugin":"<name>","doorway":"au2"\|"au3","hello":{...}}` |
| Failed to start | helper to host | `{"ready":false,"error":"<why>"}`, then the helper exits |
| Request | host to helper | `{"id":n,"request":{...}}`, with a number `id` you choose |
| Reply | helper to host | `{"id":n,"reply":{...}}`, with the same `id` |
| Couldn't do it | helper to host | `{"id":n,"error":"<why>"}` |
| Idle | helper to host | `{"bye":"idle"}`, then the helper exits |

- `doorway` and `hello` in the ready line are optional. The helper asks `hello` right away with a short timeout. If `hello` is there, you can skip your own first `hello`. Later ones are asked as usual.
- The helper gives up on a plugin that hasn't loaded after 60 seconds.
- A plugin's own error (`{"ok":false,...}`) is a normal reply.
- "Couldn't do it" means the plugin doesn't take part, the request line was broken, or the reply was over 16 MiB. A line with no `id` means the helper couldn't read a request.
- "Idle" isn't a failure. Start a new helper for the next request and wait for its ready line.
- A helper also exits when its input closes. If the pipe closes without a `bye` line, the plugin crashed or froze. Record it as failed.
- The example library limits requests to 1 MiB per line and replies to 16 MiB.

### Keeping the helper quiet and safe

- **Move the real output away first.** Before loading the plugin, redirect standard output to standard error or a file, and keep a private copy for your JSON lines. Plugins print to standard output, which would break your messages.
- **No Dock icon, menu bar or windows.** Set the activation policy to `.prohibited` (not `.accessory`) before loading any plugin, or use a background-only app.
- **Exit with `_exit`.** Do this every time (except in clean mode, below): when idle, when input closes, when finished, on a failed start and on a crash. Flush your output first. Never call `exit` or return from `main`. This skips the plugin's cleanup code, on purpose. Some plugins crash while cleaning up if their window was never shown, and that only creates crash reports.
- **Know that exiting can interrupt a plugin.** A plugin that writes a file while loading can be cut off halfway, however the helper ends. Keep a skip list of plugins known to write files when loaded, and read their presets from the manifest instead (section 5). Plugin makers are asked to stay quiet on this path (`plugin/guide/IMPLEMENTING.md` 6e).

### Exit mode

The example helper has two modes:

- `--exit-mode fast` is the default. It uses `_exit`, as above.
- `--exit-mode clean` flushes and then calls `exit(0)`, so the plugin's cleanup runs. A 5 second backup timer still ends it with `_exit` if cleanup freezes.

Both give the same status codes. Use `clean` only for a plugin known to need its cleanup. `WorkerTransport` takes `exitMode: .fast | .clean`, and `presetrelay-scan --clean-exit <file>` lists those plugins, one per line.

### Crashes and shutdown

- Catch the crash signals (SEGV, BUS, ILL, ABRT, FPE, TRAP), write a short note and end with `_exit`. Then a crashing plugin can't run cleanup code or show a crash window. TRAP is there because Swift errors and plugin checks use it. The host sees the pipe close and records the failure.
- To stop a helper, send SIGTERM, wait a moment, then SIGKILL.
- The helper also exits by itself after being idle (the example host uses 60 seconds), so a forgotten helper doesn't stay around.

### Loading the plugin

- **Audio Unit v3** (its description has the `isV3AudioUnit` flag): load it with `.loadOutOfProcess` and ask through `messageChannel(for: "presetrelay.v1")`. Forced to load inside your process, it may never finish its list.
- **Audio Unit v2:** load it with `.loadInProcess`. It only answers the custom property that way (spec 4.3).
- **Load from the main queue after the run loop has started,** and never make the main thread wait for it. A plugin that needs the main thread while starting would freeze.
- **Run every call on the main run loop** (`RunLoop.main.run()` or `NSApplication`, never `dispatchMain()`). Send each request on the main thread. JUCE and similar plugins switch to the main thread inside `load` and wait for it.
- Send one request at a time to each plugin.
- **Slow plugins:** the normal start limit is 60 seconds. A plugin that gives `startupMs` (discovery file, manifest or `hello`, spec 3.3) gets at least twice its `startupMs`, and never less than 60 seconds. Run plugins with a large `startupMs` (I suggest over 5000) one at a time, and watch memory.
- **Plugins that check the host:** some only load inside certain apps. Never pretend to be another app (by name, bundle identifier or file path) to get past this. Read the discovery file and manifest instead, and tell the user when a plugin won't load in the helper.

## 2. What a host does, step by step

1. **Find plugins that take part** (spec 3.3). Read `PresetRelay/discovery.json` in the bundle, the `PresetRelay` key in `Info.plist`, the CLAP feature, or a manifest (4.1). Don't load a plugin just to ask, unless the user turned on scanning or asked for that plugin. The same goes for reading a format's own preset list if it needs the plugin loaded.
2. **Say hello.** Send `{"op":"hello","v":1}`. The plugin takes part only if the reply has a whole number `relay`. If it's a major version you don't support, treat it as not taking part. Trust `ops` over `access`, and treat an unknown `access` as `catalog`. Don't cache `authorization`.
3. **Wait if it's still building.** If `building` is true, keep the same copy of the plugin and send `hello` every 1 to 2 seconds, for up to about a minute. Everything except `events` answers `busy` meanwhile. Never start a new copy to retry.
4. **Read the list.** Send `list`, then pass each `next` back unchanged until there isn't one. Never make or edit a cursor.
   - One full listing has one time budget (section 4).
   - If a page's `revision` differs from the first page's, start over. Give up after 3 restarts and try later.
   - If a page fails with anything but `busy` or `rate_limited`, throw away the partial list, mark it incomplete and retry later.
   - Don't retry a `bad_request` with the same cursor.
5. **Check each preset** as you read it (section 4). Drop what fails and count what you dropped.
6. **Cache the list** by `revision`. If the plugin has `events`, call it (without `since` the first time, then with the returned `next`). A `catalogChanged` event means read the list again. An unknown `since` isn't an error, it gives one `catalogChanged` and a new cursor. Without `events`, check `hello.revision`.
7. **Load and check** (level 2 and up).
   - Set up audio resources before `load`.
   - Load a preset you haven't tried before in a helper. If the helper dies during that load, remember the ID, never retry it on your own, and tell the user.
   - After `{ok:true}`, check `current` every 100 ms for up to about 2 seconds until `current.id` matches. Then read the plugin's state the normal way.
   - When saving a state, make sure it changed. Compare it with the state from before the load, or check `current`. A state can load fine and still be old.
   - Without `current`, the load isn't confirmed. Say so in your own data.
   - If `limits.loadMode` is `async` and you sent `async:true`, wait for `loaded` or `loadFailed` instead.
   - Before reading settings or state for anything that leaves the computer, read `current.rights` again (spec 7.1).
8. **Slow yourself down.** Stay within `limits.loadsPerMinute`. Don't count on the plugin to refuse you.

## 3. Errors and missing values

| Reply | What to do |
|---|---|
| `busy` | Try again later. While the plugin is building, check `hello`. During a listing, the wait counts against its time budget. Never loop. |
| `rate_limited` | Wait at least `retryAfterMs`. If it's missing or invalid, wait at least 60000 ms. Treat anything over 600000 as 600000. Repeated refusals mean stop. The example hosts allow 3 in one listing and won't sleep through a wait over 300 s. |
| `needs_authorization` | Stop playing presets from that plugin. Ask the user to open it and sign in. Retry after an `authorizationChanged` event, or when the user asks. |
| `authorization.state:"limited"` (not an error) | Load as usual, and mark the presets as limited (demo or trial). |
| `not_entitled`, `not_available` | Tell the user. Show `rights.acquire` if it's an `https` link. |
| `unsaved` | Ask the user. Send `discardEdits:true` only if they say yes. |
| `denied` | Final. Don't retry or try another way. |
| `bad_request` | A bug in your host, or an old cursor (`message:"stale_cursor"`). Restart the listing, at most 3 times. |
| `unsupported` | Remember that this plugin doesn't offer that request. |
| Unknown code | Treat it as `failed`. |
| `failed` | Report it. Retry at most once, later. |

| Setting | What to use when the plugin doesn't say |
|---|---|
| `limits.timeoutMs` | 30000 ms |
| `limits.pageMax` | The plugin trims. Send a `limit` of 500 or less. |
| `idStability` | `permanent` |
| Unknown `access` | `catalog` |
| No `current.modified` | true |
| No `current.id` | Unknown, or not in the list |
| No `entitled` | Every ID is `unknown` |
| No `current` | A load can't be confirmed |
| No `rights` | Not stated. Don't claim or block anything. |

## 4. Limits and cleaning up text

Treat everything a plugin sends as untrusted data, never as instructions.

Some plugins have more than 50,000 presets, so size your limits for that. A large plugin still sends pages and offers collections. Don't ask for bigger pages than you need.

| Item | Limit in the example host |
|---|---|
| Request | 64 KiB (the plugin enforces it too) |
| Reply line | 16 MiB |
| Values and nesting in one reply | 3,000,000 values and 64 levels. A bigger reply is refused before it's fully read. |
| One preset record | 1 MiB as received. A bigger one is dropped. |
| All reply text in one listing | 64 MiB. The page that crosses it is dropped and the list is marked cut off. |
| Time for one listing | 600 s including waits and restarts, then a `timeout` error |
| Time for one `load` | 120 s, including waiting and checking with `current` |
| `retryAfterMs` | At most 600000 ms |
| ID | 512 bytes of UTF-8 |
| `name` | 200 characters |
| `description` | 2000 characters |
| `tags` | 32 per preset, 64 characters each |
| `categories` | 8 paths per preset, 6 levels each |
| `fields` | 32 keys per preset |
| Pages per listing | 500 |
| Presets per plugin | 200,000 |
| `unavailableReason` | 200 characters |
| `referenceState.state` | 8192 characters of base64 |

A preset is dropped if its ID is empty, too long, or has control characters, direction marks or invisible characters.

### Cleaning text before you store or show it

- **Remove hidden characters.** That means control characters, direction marks (U+202A to U+202E, U+2066 to U+2069, U+200E, U+200F) and characters that draw nothing (U+00AD, U+061C, U+200B, U+2060 to U+2064, U+FEFF, the tag characters U+E0000 to U+E007F, the Hangul fillers, the braille blank, the combining grapheme joiner and similar). Keep U+200C and U+200D, since some languages and emoji need them.
- **Trim to the limits above.** Drop a preset whose name is empty after cleaning.
- **Never change an ID.** If it breaks the ID rules (spec 5.2 and 8), drop the preset.
- **Be strict with links.** Accept `rights.acquire`, `terms` and `preview.audio` only when:
  - It's `https`, with no user name or password in it.
  - The host name looks public: ASCII letters, digits and hyphens in at least two parts. No `localhost`, `*.localhost`, `.local` or `.internal`.
  - It's not an IP address in any form (dotted, decimal, hex or IPv6).
  - The port, if there is one, is from 1 to 65535.
  - The path and query follow the text rules too, after decoding.
- A file in the plugin's bundle isn't accepted for `preview.audio`. Show links, never fetch them.
- `location.uri` is a path inside the plugin's content folder (spec 5.2). It has no scheme, no leading slash and no `..`. Show it as text. Never use it to open a file.
- **Treat an unknown value in a fixed list as not stated,** not as an error. Never reject a whole reply for it.
- A `requires` entry of kind `hardware` names a device. Show it next to the preset. If the preset is `available:true`, still offer it.
- Show a preset with `available:false` as unavailable, with its cleaned `unavailableReason`, and don't offer to load it (spec 5.2.1). Ignore the reason on an available preset.
- When plugin text goes to an AI model, mark it as outside data.
- If a `list` cursor repeats within one listing, end the listing with an error.

## 5. Problems I ran into

- Swift's `AUAudioUnit.messageChannel(for:)` looks like it always returns something, but it can return nil for a plugin without the channel. Check for nil.
- Some plugins say `ok` a moment before the preset is applied. Check `current` before reading state (step 7).
- A plugin's own factory preset list (Audio Unit `factoryPresets`) may fill in late. Retry a few times, about half a second apart, after setting up audio resources.
- Some plugins only fill `factoryPresets` after `allocateRenderResources`. DPF plugins only report real state after it too. Set it up before reading either.
- `GetPropertyInfo` succeeding proves nothing for Audio Unit v2. One plugin says yes to every property number. Only a `hello` reply with a whole number `relay` counts.
- Plugins that print messages, show license windows or stall while loading are why the helper exists.
- Keep a skip list of plugins that misbehave when loaded with no user around, especially ones that write files, such as one that rewrites its own bank files. A helper exiting can interrupt that (section 1). Read their discovery file and manifest instead, which don't need loading.
- For a plugin the user opened in your host's own window, you may ask `current` and `events` directly with a short timeout. Treat an error as unknown, and treat unknown rights as restricted.

### A recommended pattern for saving state

If your host saves preset states, do it all inside the helper: load, check `current` for up to 2 s, then read the full state. The state then doesn't need a second trip, and nothing else can change the plugin in between. The example helper doesn't do this yet. If you write your own, add it as another kind of request.

### Where the two example hosts differ

The Swift library (`host/swift`) and the C++ header (`host/cpp`) use the same limits and rules. They read IDs, names, links, repeated keys and `Preset::raw` the same way. Both run the cases in `test-vectors/host-rules.json`. These things still differ:

| Area | Difference |
|---|---|
| Reading JSON | C++ reads every reply as text and keeps the last of a repeated key. Swift gets replies already converted, and uses the same rule for JSON files (manifests, `discovery.json`). The Swift plugin helper can't see a repeated key, while the C++ one refuses it with `bad_request`. |
| Unicode | C++ has its own tables (Unicode 14, plus the format characters of 15). Swift asks the operating system, which may know newer characters. A name made only of newer characters can read differently. |
| Counting | Both count characters the same way. For the 64 MiB listing limit, Swift counts the size of the presets it keeps, and C++ counts reply text. |
| Async loading | Swift's 120 s covers waiting for `loaded`. C++'s covers the whole call, including the check. |
| Unavailable presets | The Swift plugin helper answers `not_available` before calling your load code. The C++ one leaves it to your code. The spec allows both (6.4). |

A plugin that wants to read the same everywhere avoids repeated keys and invisible characters, and uses plain ASCII names in links. `dev/testhost/hostagree.cpp` checks that everything the C++ plugin helper accepts also works in the C++ host.

### Reading the preset marker from saved state (draft, optional)

A plugin may note its loaded preset in its Audio Unit state, under the key `PresetRelay` (spec Appendix E.4). This works without sending any PresetRelay request and without loading the plugin. It also works for a plugin running in a separate process, and for a state from a saved project, channel strip or patch file.

To read it, get the plugin's state:

- **v2:** `kAudioUnitProperty_ClassInfo`, which is what hosts save.
- **v3:** `fullState`, and `fullStateForDocument` if the plugin changes it.

Then read the value of that key. It has `relay` 1 and a text `id`.

- Read it when you already read state (saving, closing or showing a project). Do it off the main thread with a timeout, and never on a timer. Some plugins call back into the host while producing state.
- It's only a hint about the last state you read, not live edits.
- A missing marker means unknown, not "nothing loaded."
- Check the `id` and the object against the limits in section 4. Ignore a `relay` other than 1 or a shape you don't know.
- Look up rights in your cached list by `id`. Never take them from the marker.
- Don't require `revision`. Plugins shouldn't write it.
- Treat a marker in someone else's project as untrusted.
- Never write it.

### Reading the preset's name (draft, optional)

A plugin SHOULD also report the loaded preset's name in the format's usual place (spec Appendix E.5): `kAudioUnitProperty_PresentPreset` and the `name` key of the state for Audio Unit v2, or `AUAudioUnit.currentPreset` for v3. This works when the plugin runs in a separate process.

- Treat it as display text only. Clean it like any plugin text and limit what you show. A plugin should send at most 128 bytes.
- Don't take rights or identity from it, and don't look up a preset by name. Use the marker's `id`.
- `Untitled`, empty or missing means unknown.
- The name may stay after an edit. The marker's `modified` says if it was edited.
- Read it off the main thread, when you already read state.

### Placeholder preset lists: telling real names apart (spec 6.3)

Many plugins have a preset list full of empty slots like `Program 001`. On one Mac, I checked 213 Audio Units. 92 return a `factoryPresets` list, and only 13 have real names. Of 152 VST3 instruments, 57 have program lists, and every one is just placeholders.

A host reading a format's own list needs to tell them apart. [`../tools/placeholders.py`](../tools/placeholders.py) does this and tests it.

**A name is a placeholder** if, after trimming spaces and ignoring case, it is:

1. Empty, or only digits.
2. One of: `untitled`, `default`, `init`, `initial`, `empty`, `none`, `no preset`, `new`, `new patch`, `new program`, `new performance`, `basic`, `program`, `preset`, `patch`.
3. In angle brackets, such as `<disabled>` or `<empty>`.
4. A word and a number. The words are `prog`, `program`, `preset`, `patch`, `slot`, `user`, `bank`, `set list slot`, `program change`, `programchange` and `midi program` (`Prog 12`, `Program 001`, `Set List Slot 0`, `ProgramChange1`).
5. A MIDI description: `[program change ]midi channel N program N`.
6. A cut off MIDI label starting `programchan` (all Arturia VST3 program lists).

**A list is a placeholder** (ignore it) if any of these is true, looking at up to the first 32 names:

- There are fewer than 2 names.
- At least 90% are placeholder names.
- At least 90% are the same name, ignoring case.

A list with a few placeholders among real names (like `INIT` first) is real. A long list isn't automatically real, since some plugins return 128 `Untitled`.

On one Mac, 13 Audio Units passed. 79 Audio Unit lists and all 57 VST3 program lists were placeholders. A plugin that supports PresetRelay always wins over its own format's list.

## 6. Testing your host

`test-vectors/messages/invalid/` has bad replies your host should survive without crashing:

- An ID of 513 bytes made of multi-byte characters.
- An ID containing a null character.
- An `acquire` link that's `http`.
- An `events` reply without `next`.
- A `list` reply without `revision`.
- A `rate_limited` error without `retryAfterMs`.

Also test text with direction marks, and a `list` whose `next` repeats. The schema can't describe those two.

## 7. Using the Swift library

`host/swift` handles sections 1 to 5 for macOS 12 and later. This asks Odin 2 for its presets. It assumes the helper program (`presetrelay-worker`) is next to your app:

```swift
import PresetRelayHost
import PresetRelayHostProcess

let transport = try WorkerTransport(target: .audioUnit(type: "aumu", sub: "ODIN", mfr: "WAWA"))
defer { transport.shutdown() }
let client = RelayClient(transport: transport)
let hello = try await client.hello()
let listing = try await client.listAll()
print(hello.plugin.name, hello.access, listing.presets.count, listing.drops.total)
if let first = listing.presets.first { print(LLMText.wrap(first.name)) }
```

Add the package with `.package(path: "<repository>/host/swift")` and the products `PresetRelayHost` and `PresetRelayHostProcess`. Build `presetrelay-worker`, and pass its location as `workerExecutable:` if it isn't next to your app.

The library has three parts:

| Part | What it does |
|---|---|
| `PresetRelayHost` | The client, text cleaning, paging, errors, load limits, discovery and manifests. Foundation only. |
| `PresetRelayHostAudioUnit` | Talks to Audio Unit v2 plugins inside your app and v3 extensions outside it. |
| `PresetRelayHostProcess` | Runs one `presetrelay-worker` per plugin. |

`RelayClient` also offers `get`, `collections`, `current`, `entitled`, `events`, `load` and `referenceState`. `PluginLocator` lists installed Audio Units. `Discovery` reads discovery information without loading anything.

The `presetrelay-scan` tool in the same package is a complete example. It only asks plugins that say they support PresetRelay, plugins you name with `--plugin`, or every plugin with `--ask-all`. `--skip <file>` leaves out plugins that misbehave.

`scripts/integration.sh` tests the library against Odin 2, Surge XT and Surge XT Effects, which must be installed. In C++, `startLimitMs` and `isHeavy` match `Startup.startLimit(startupMs:)` and `Startup.isHeavy(startupMs:)`.

### Asking a plugin your host is already running

`AttachedAudioUnitTransport` (in `PresetRelayHostAudioUnit`) wraps an `AVAudioUnit`, `AUAudioUnit` or `AudioUnit` you've already loaded. It's safe to use on a running plugin:

- It never loads, unloads, sets up or changes the plugin, and never touches audio.
- It only sends `hello`, `current` and `events` (`AttachedAudioUnitTransport.allowedOps`). Anything else throws `RelayError.transport("op not allowed on an attached instance: <op>")` without touching the plugin.
- It doesn't own the plugin. It holds an `AVAudioUnit` or `AUAudioUnit` weakly, and a released one gives `RelayError.transport("instance is gone")`. It can't check a raw `AudioUnit`, so don't call it after you've disposed of that.

Which plugins it works with:

- Both v2 and v3 work. A missing v3 channel gives `.notParticipating`.
- An `AUAudioUnit` only reaches the v3 channel. For a v2 plugin, pass its `AVAudioUnit` or `AudioUnit`.
- A v2 plugin you loaded in a separate process (`isLoadedInProcess` is false) gives `.notParticipating` without being called, because Apple doesn't pass custom properties across (`-10879`). It can't detect this for a raw `AudioUnit`, so don't use one for such a plugin.

About timing:

- The call runs on the main thread, so the main run loop must be running.
- You never wait longer than `timeout` (2 s by default, the most for any `send`), then you get `RelayError.timeout`. Call it from any task or thread.
- If the plugin freezes, the main thread stays busy until it returns. Keep the timeout short and treat errors as unknown.

```swift
import AVFoundation
import PresetRelayHost
import PresetRelayHostAudioUnit

// `unit` is the AVAudioUnit your host already instantiated and runs. The transport holds it weakly.
func askRunningInstance(_ unit: AVAudioUnit) async {
    let transport = AttachedAudioUnitTransport(unit, timeout: 2)  // read-only: hello, current, events
    let client = RelayClient(transport: transport)
    do {
        let hello = try await client.hello()
        let current = try await client.current()
        print(hello.plugin.name, current.id ?? "no preset id")
    } catch RelayError.notParticipating {
        // the plugin does not take part: nothing to show
    } catch {
        // timeout, "instance is gone" or a plugin error: treat as unknown, do not retry in a loop
    }
}
```

## 8. Notes on the spec

The rules are in `spec/SPEC.md` (6.3, 7.1, 7.2). This section explains them.

### Adapters for plugins without PresetRelay (spec 6.3)

A host can turn what a plugin format already provides into the same preset records as spec 5.2, so one piece of code handles both. Mark where they came from with your own label, such as `source:"native"`, and never send that to a plugin.

| Source | What you can get |
|---|---|
| CLAP preset-discovery | `id` (the load key or location), `name`, `creator`, `description`, `tags` (features), `pack` (soundpack), `created`, `modified`. `origin` comes from the provider. |
| VST3 `IUnitInfo` and `.vstpreset` | `id`, `name`, and `categories` or `fields` from the file's info. Only if the names are real. |
| Audio Unit `factoryPresets` | `id` (the number) and `name`. Only if the names are real. |

Use the placeholder rules above to decide if names are real.

Give adapter IDs a prefix so they can't clash with a plugin's own, such as `native/clap/<location>#<load key>`, `native/vst3/<program list>/<index>` or `native/au/<index>`. A plugin that also supports PresetRelay may give the native location in `location`, so you can merge the two lists.

Adapters belong to the host. They let a maker do nothing and still show up. That's why a CLAP plugin with preset-discovery needs no PresetRelay code for level 1.

### Protected presets (spec 7.1)

A host only knows which preset it loaded itself. If the user picks one in the plugin's own window, only the plugin knows. So a plugin with some protected content puts `rights` in `current`, and a host checks right before each read, since the user can switch presets in between.

- `current.rights` is for plugins with mixed content. If everything is protected, `hello.policy` says so at level 1.
- If `current.id` covers presets picked in the plugin's window, you can look up rights in your own list. `current.rights` also covers presets that aren't in the list.
- Audio Unit v2 `current` only works inside your process. A host that runs plugins separately for safety (section 1) usually can't ask. For a v2 plugin with mixed content, it can only trust what it loaded itself, as long as nothing else changed. Otherwise the preset is unknown, and for a plugin with protected content, treat it as `restricted` before reading settings or state.
- A host that must not send settings or state anywhere may still send the preset's name, tags and a description of how it sounds. Those reveal little about how it's built.

### Protective defaults (spec 7.2)

- `render` means audio that leaves the computer. Your own previews and measurements count as `analysis`. Otherwise `render: ask` would ask on every preview.
- `share: deny` is a notice, not a lock. A host can't stop a user from saving by hand in the plugin. "Share only with an owner" needs a receiving host that can ask `entitled`.
- `capture` covers what a host saves on its own, not the user saving. When the user presses save or add to library in the plugin's window, mark the copy `restricted` and record where it came from, so AI, sharing and render rules still apply.
- The default table is guidance for hosts. Only what the plugin states is sent.
