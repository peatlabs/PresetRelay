# PresetRelay for host developers

You're building a DAW, a librarian or a preset browser, and you want to show people their presets by name. PresetRelay lets a plugin hand you that list itself, with categories, tags and packs. You don't have to scan its files or work out its formats. If the plugin allows it, you can also ask it to load a preset by ID. The plugin does the loading, so its license checks still apply.

Plugins decide how much to share, and many won't take part at all. Your host should work the same as ever when they don't.

## What you'd need to do

It depends on what you're building with:

- **Swift on macOS:** add the package in [`swift/`](swift/) as a local package. It asks Audio Units for their presets and runs each plugin in its own helper process, so one bad plugin doesn't take your app down.
- **C++:** copy [`cpp/presetrelay_host.hpp`](cpp/presetrelay_host.hpp). You write one function that sends a request to a plugin and returns the reply. The header does the rest, on any platform.
- **Anything else:** follow [`guide/HOSTING.md`](guide/HOSTING.md) and use the test files below to check your work.

Whichever you pick, treat everything a plugin sends as untrusted text. Both libraries clean it for you.

## Try it

This builds the scan tool and asks one installed plugin for its presets:

```
cd host/swift
swift build
.build/debug/presetrelay-scan --plugin "Surge XT"
```

Run `.build/debug/presetrelay-scan --help` for the other options. `swift test` runs the tests without any plugins installed.

The stock Surge XT doesn't speak PresetRelay yet. To see a full list, use the [test forks listed in `STATUS.md`](../STATUS.md).

## Using the C++ header

```cpp
#include "presetrelay_host.hpp"
using namespace presetrelay::host;

Client client([&](const std::string& request, std::chrono::milliseconds timeout) {
  return myPluginCall(request, timeout);   // however your host reaches the plugin, throw TransportError if it fails
});
auto listing = client.listAll();           // value() or error(), no exceptions
```

The header never loads a plugin, starts a process or creates a thread. See [`cpp/README.md`](cpp/README.md) for the full API.

## Limits

- The Swift library only loads Audio Units, on macOS 12 and later. It doesn't load CLAP or VST3 plugins yet.
- The C++ header doesn't load plugins at all. That part stays in your host.
- The two libraries follow the same rules, with a few small differences listed in [the guide](guide/HOSTING.md#where-the-two-example-hosts-differ).
- Neither one is in a package registry.

## Where to go next

- [`guide/HOSTING.md`](guide/HOSTING.md): how to find plugins that take part, ask them safely and handle errors. Section 7 covers the Swift library.
- [`../spec/SPEC.md`](../spec/SPEC.md): the exact requests and replies. Its first section is the whole protocol on one page.
- `../schema/` and `../test-vectors/`: message schemas, a sample catalog and a fixed test conversation.
- [`../docs/SECURITY-MODEL.md`](../docs/SECURITY-MODEL.md): what's protected and what isn't.

Corrections and better ideas are welcome.
