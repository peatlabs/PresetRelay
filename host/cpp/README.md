# PresetRelay host core for C++

`presetrelay_host.hpp` is one header, C++17, no dependencies, for hosts (DAWs, librarians, assistants) that want to read
the presets plugins offer through PresetRelay. It implements `host/guide/HOSTING.md` sections 2 to 5 and the host rules of
`spec/SPEC.md` (3, 5, 6, 8, 10). The header is Apache-2.0 (`LICENSE`); this README is CC0 like the other documents (`LICENSE-SPEC`).

Your host keeps loading plugins and reaching them its own way (an Audio Unit property, a VST3 interface, a CLAP extension,
a helper process). You give the library one function that carries a request line to one plugin instance and returns the
reply line. The library never loads a plugin, starts a process, opens a file or creates a thread, so it can sit next to any
plugin loader and never touches the audio path. Call it from a worker thread: replies can take up to the plugin's timeout,
and a `hello` on a plugin that is still building waits up to a minute.

## Example
```cpp
#include "presetrelay_host.hpp"
using namespace presetrelay::host;

// Any way of reaching the plugin: JUCE, an AudioUnit custom property, a pipe to a helper process.
Transport viaMyPluginLoader = [&](const std::string& requestJson, std::chrono::milliseconds timeout) {
  return myPlugin.relayCall(requestJson, timeout);   // returns the reply JSON; throw TransportError if it fails
};

Client client(viaMyPluginLoader);
auto hello = client.hello();                          // Result<Hello>
if (!hello) { log(hello.error().code, hello.error().message); return; }
auto listing = client.listAll();                      // Result<Listing>: paged, restarted, checked, cleaned
if (!listing) return;                                 // nothing from a failed listing is kept
for (const Preset& p : listing.value().presets)       // ids, names, tags, rights: all cleaned and capped
  show(p.name, p.tags);
auto r = client.load(listing.value().presets[0].id);  // throttled, verified with `current`
if (r && r.value().verification == Verification::Verified) /* the preset is in the plugin */;
std::string forModel = wrapForLLM(listing.value().presets[0].name);   // marks plugin text as third-party data
```
`host/cpp/example/scan_json_stdin.cpp` is a complete small program: it asks an in-process mock plugin, or with `--pipe`
speaks the worker line format of HOSTING.md section 1 on stdout and stdin.

## What is in it (namespace `presetrelay::host`)
| Name | What it does |
|---|---|
| `Transport`, `TryTransport`, `TransportError` | The one function the host supplies. `Transport` returns the reply text and may throw `TransportError`; `TryTransport` returns a `Result` for builds without exceptions (`Client::fromTry`). |
| `Client` | `hello` (waits out `building`, once-only `offerHello` for a hello you already have), `listAll`, `get`, `collections`, `collection`, `current`, `entitled`, `events`, `load`, `referenceState`, `exportState`. One call at a time per instance. |
| `Result<T>`, `RelayError` | A value or an error. `RelayError` has `kind` (`NotParticipating`, `Timeout`, `Transport`, `Protocol`, `Plugin`), the plugin's `code`, `message` and `retryAfterMs`. With exceptions on, `result.orThrow()` throws `RelayException`. |
| `Sanitizer` | Text hygiene (control, bidirectional and invisible characters removed, caps), id rules (1 to 512 bytes, no NUL, no control or invisible character), `https`-only links to public hosts, relative-only `location.uri`, unknown enumeration values read as unspecified. |
| `HostCaps`, `HostDefaults`, `ClientOptions`, `Clock` | The caps and defaults of HOSTING.md sections 3 and 4 (30000 ms timeout, 60000 ms retry, 3 listing restarts, 500 pages, 200,000 presets, 64 MiB of reply text and 10 minutes per listing, 1 MiB per record) and an injectable sleep and clock so tests run instantly. |
| `Hello`, `Preset`, `Listing`, `Current`, `Event`, `StateBlob`, ... | The cleaned data. `Hello::rightsFor` and `policyFor` resolve rights and policy per key (preset, pack, plugin). |
| `PlaceholderFilter::isGeneric`, `isPlaceholderList` | Exact port of `host/tools/placeholders.py`: real preset list or MIDI program slots. |
| `wrapForLLM` | Wraps cleaned text in `<third_party_data>`; angle brackets inside are escaped. |
| `parseDiscovery`, `parseDiscoveryText`, `parseManifest`, `parseManifestText`, `manifestPaths`, `ScanPolicy` | Discovery files and manifests from text; the host reads the files. |
| `Value`, `parse` | The strict JSON type and parser the header uses; usable on its own. |

## Errors
No function of the client or parser throws. `listAll` returns an error and no presets when any page fails; a repeated cursor
is a `Protocol` error; a `rate_limited` reply always carries a positive `retryAfterMs` (60000 when the plugin gave none);
unknown error codes arrive as `failed`; `denied` is final and the caller must not retry it. HOSTING.md section 3 lists what
a host does for each code; the client sleeps through `busy` and short `rate_limited` waits inside paged calls only (through
the injected `Clock`) and returns everything else to you.

## JSON
`parse` follows RFC 8259 strictly: no comments, trailing commas or BOM, no raw control characters in strings, UTF-8 checked
(overlong forms, surrogates and values above U+10FFFF are errors), `\u` escapes with surrogate pairs (a lone surrogate is an
error), nesting at most 64 deep, at most 16 MiB and 3,000,000 values (`ParseLimits`). A repeated key keeps the last value
everywhere, so a host and its log read the same thing (the Swift library does the same for JSON files, see HOSTING.md section 5); objects are sorted by key, not in document order. Numbers without
fraction or exponent that fit 64 bits are exact; other numbers are accurate to a few units in the last place (the parser
avoids `strtod` because it follows the process locale).

## Differences from the Swift library
- No Audio Unit transport, worker process or plugin locator: the host brings those. No file access: `Discovery` takes text.
- Errors are `Result<T>`, not `throws`; no `async`: calls block the calling thread, and waits go through `Clock::sleep`.
- Both libraries count text caps in Unicode code points. A cut can end inside a joined emoji sequence; the text stays
  valid UTF-8.
- Case folding in `PlaceholderFilter` covers ASCII, Latin-1, Latin Extended-A, Greek and Cyrillic; digits cover ASCII and
  the common decimal blocks. Whitespace follows `placeholders.py`.
- Links are checked by a small `https` URL rule instead of `URL`: a public ASCII host name of at least two labels (no
  `localhost`, `.local`, `.internal`, IP address in any spelling or IPv6 literal), a port of 1 to 65535, no user
  information, no space or URL-unsafe character such as `<`, `>`, a quote or a backslash, no control, bidirectional or
  invisible character even when percent-encoded.
- `Preset::raw` is empty unless `ClientOptions::keepRaw` is set: a kept record costs several times its wire size.

## Limits
- One `Client` per plugin instance, one call at a time, no internal locking.
- The host decides whether a plugin may be loaded to be asked (HOSTING.md step 1); `ScanPolicy` only encodes the rule.
- Timeouts are passed to your `Transport`; enforcing them is the transport's job. The library does not interrupt a call.
- Replies over 16 MiB, requests over 64 KiB, pages over 500 and lists over 200,000 presets are refused or truncated
  (`Listing::truncated`). So is a listing whose replies add up to more than `HostCaps::listingBytes` (64 MiB; the page
  that crosses it is not kept), and a record over `HostCaps::recordBytes` (1 MiB) is dropped as malformed.
- A listing gets `HostDefaults::listingDeadlineMs` (10 minutes) and a `load` gets `loadDeadlineMs` (2 minutes), waits and
  restarts included; after that the call returns a `Timeout` error. A `retryAfterMs` above `kMaxRetryAfterMs` (10 minutes)
  counts as 10 minutes.

## Tests
```
make host-cpp-test     # clang++ -std=c++17 -Wall -Wextra -Wpedantic -Werror, then the same under ASan and UBSan
make host-cpp-fuzz     # parser and cleaners fuzzed under the sanitizers for 60 s (HOSTCPP_FUZZ_SECONDS=...)
```
`test/host_test.cpp` mirrors the Swift tests (paging, restarts, repeated cursors, building, busy, rate limits, throttling,
load verification, sanitizer caps, placeholders, discovery), replays every file in `test-vectors/messages/valid` and
`invalid` through all client calls, replays `test-vectors/dialogue.json` against a stub built from the fixture catalog
(with the `$capture`, `$ref`, `$repeat` and matcher rules of `tools/vectors.py`), and mutates the vectors for the fuzz run.
Run the binary directly with `--fuzz N`, `--fuzz-seconds S` or `--seed N`.
