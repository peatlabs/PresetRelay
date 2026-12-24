# Contributing

Corrections, better ideas and new versions in other languages are welcome. The spec is still a draft, so please open an issue before making a large change.

## Running the checks

Run these from the main project folder. To run everything you need macOS with full Xcode, Python 3, `clang++` and `zsh`. The Swift and `relaycheck` steps only work on macOS. Nothing here has been run on Windows, so Windows isn't supported yet.

First, install the one Python package:

```
pip3 install -r requirements.txt
```

`make test` runs every check that doesn't need an installed plugin. The CLAP tests are skipped unless `CLAP_INCLUDE` is set (see below). You can also run them one at a time:

```
make test                                         # everything below, plus the host libraries
python3 tools/vectors.py schema-selftest          # checks the schema against good and bad examples
python3 tools/test_manifest.py                    # the manifest tool
tools/check-helpers.sh                            # name check: no network, process, file writing or environment calls in the helpers
tools/test-check-helpers.sh                       # makes sure the name check catches a planted bad call
make unit-tests                                   # builds and runs the C and C++ helper tests under build/
plugin/relaycheck/build.sh                        # builds relaycheck, then:
build/relaycheck <plugin>                         # tests a plugin (.component, .vst3, .clap, or an .app with an AUv3 extension)
```

- `make host-test` runs the Swift host library tests (`swift test` in `host/swift`).
- `host/swift/scripts/integration.sh` adds the tests that need installed plugins.
- `relaycheck` needs the CLAP headers to test CLAP plugins. Download `https://github.com/free-audio/clap` and set `CLAP_INCLUDE` to its `include` folder. The headers are never stored in this project.
- `python3 tools/vectors.py replay <your program>` runs a fixed test conversation against code in any language.

`dev/README.md` lists every test and what it needs. Also see `plugin/relaycheck/README.md` and `plugin/guide/IMPLEMENTING.md` section 9.

## Licences

- Code you contribute is under Apache-2.0 (`LICENSE`).
- The spec, schema and documents are CC0, free for anyone to use (`LICENSE-SPEC`).
- Changes to the JUCE patches in `plugin/sdk/juce/` stay under JUCE's licence.

## Sign-off

Sign your commits with `git commit -s`. This says you wrote the change, or you have the right to submit it. It's known as the [Developer Certificate of Origin](https://developercertificate.org/).

## Style

- Keep the helpers small, with no outside code needed.
- If you change a MUST or SHOULD in the spec, say why in your pull request.
- If you add a feature, add a test example or a `relaycheck` check for it.

## Issues and pull requests

Please use the templates. Say what you changed and which checks you ran. Open an issue before a large change.

## Release checklist

1. `make test` passes on a fresh copy of the project, with `CLAP_INCLUDE` set so the CLAP checks run.
2. `python3 tools/amalgamate.py` leaves `plugin/single/PresetRelay.hpp` unchanged.
3. `STATUS.md` and `CHANGELOG.md` say what this release does and doesn't cover.
4. The spec version, the schema and the test examples agree. Examples are added, never renamed or removed.
5. Every code file has its licence header. No file holds a password or key, a home folder path or a private name.
6. The GitHub tests pass on the commit you tag, and the actions are still pinned to full commit hashes.
7. Tag the release and attach the single header and the schema.
