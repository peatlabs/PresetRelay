# Development material

Test hosts, throwaway test plugins and the format survey used to build and check PresetRelay itself. Plugin makers and host developers never need anything in this folder.

- `testhost/`: unit tests, fuzz test and host-side test programs. `make build` builds the ones that need no plugin; see "Test hosts and unit tests" below.
- `testplugin/`: throwaway plugins (Audio Unit v2, Audio Unit v3, CLAP) that answer PresetRelay and make no sound; see "Test plugins" below.
- `probe/`: the survey tool and its results (`probe/RESULTS.md`) that measured what installed plugins answer.
- `test-plugins.sh`: installs and removes the test Audio Units on a development Mac.

## Test plugins (`testplugin/`)

Throwaway plugins that answer PresetRelay and make no sound. They exist so the checker and the host tests have something to talk to.
All build output goes to `build/testplugin/`.

| Plugin | Format | Identity | Built with | Source |
|---|---|---|---|---|
| `PRTestAU.component` | Audio Unit v2 (property doorway) | `aumu PCt1 PCnx` | `dev/testplugin/build.sh` | `PRTestAU.c`, `Info.plist` |
| `PRTestAUv3.app` | Audio Unit v3 app and extension (message channel) | `aumu PCt3 PCnx` | `dev/testplugin/v3/build.sh` | `v3/App.swift`, `v3/Ext.swift` |
| `PRTestCLAP.clap` | CLAP (extension `presetrelay/1`) | | `dev/testplugin/clap/build.sh` (needs `CLAP_INCLUDE`) | `clap/PRTestCLAP.cpp` |

`PRTestAU` echoes each request's `op` and implements no catalog. It exercises the property mechanism (`hosttest`), not the protocol, so
`relaycheck` does not apply to it. `PRTestCLAP` and `PRTestAUv3` are the conformant ones.

`dev/test-plugins.sh install` copies the Audio Units where the system finds them (`~/Library/Audio/Plug-Ins/Components` and
`~/Applications`); `remove` takes out exactly those copies. Run `build/relaycheck` against the conformant ones, or the host tests listed below (`hosttest`, `hosttest3`, `blobtest`).

## Test hosts and unit tests (`testhost/`)

`dev/testhost/build.sh` builds the tests into `build/testhost/` (the ones in `dev/testplugin/` go to `build/testplugin/`). Run it from anywhere;
`dev/testhost/build.sh --list` prints the names, `dev/testhost/build.sh all` builds every test whose inputs are present.
`make test` builds and runs the standalone ones.

Plugin identities are four-character codes: `<type> <sub> <mfr>`, for example `aumu PCt1 PCnx`.

| Test | Needs | Run | Standalone |
|---|---|---|---|
| `header_test` | nothing | `build/testhost/header_test` | yes |
| `catalogtest` | nothing | `build/testhost/catalogtest` | yes |
| `markercheck` | nothing (the state marker group of relaycheck against a `Catalog`) | `build/testhost/markercheck` | yes |
| `fuzztest` | nothing (built with the address and undefined-behaviour sanitizers) | `build/testhost/fuzztest [iterations] [seed]` | yes |
| `ctest` | nothing (the C API from a pure C program) | `build/testhost/ctest` | yes |
| `hostagree` | nothing (every record the C++ helper accepts must parse in the C++ host) | `build/testhost/hostagree` | yes |
| `prcatalogtest` | nothing | `build/testhost/prcatalogtest` | yes |
| `vectors_cpp`, `vectors_c`, `vectors_swift` | nothing (the dialogue replayed against the C++, C and Swift helpers) | `python3 tools/vectors.py replay build/testhost/vectors_c test-vectors/catalog.fixture.json` | yes |
| `single-routes-test.sh` | nothing (compiles the VST3 doorway and the JUCE include block against `plugin/single/PresetRelay.hpp` alone; part of `make single-test`) | `dev/testhost/single-routes-test.sh` | yes |
| `windows-macros-test.sh` | nothing (compiles every C++ header with `min` and `max` defined as macros, as `<windows.h>` does; `make windows-macros-test`) | `dev/testhost/windows-macros-test.sh` | yes |
| `vst3check` | a `.vst3` that speaks PresetRelay (a Surge XT fork build); `VST3_SDK` at build time | `build/testhost/vst3check /path/Plugin.vst3` | no |
| `testhost` | any Audio Unit that speaks PresetRelay | `build/testhost/testhost <type> <sub> <mfr> [presetId]` | no |
| `statetest` | an Audio Unit with two presets (Odin 2 or Surge XT fork) | `build/testhost/statetest <type> <sub> <mfr> <idA> <idB>` | no |
| `runlooptest` | a JUCE Audio Unit with two presets | `build/testhost/runlooptest <type> <sub> <mfr> <idA> <idB>` | no |
| `referencetest` | an Audio Unit that offers `referenceState` | `build/testhost/referencetest <type> <sub> <mfr> <id>` | no |
| `leveltest` | an Audio Unit that honours `PRESETRELAY_ACCESS` and `PRESETRELAY_LOADS_PER_MINUTE` (Odin 2 or Surge XT fork) | `build/testhost/leveltest <type> <sub> <mfr> <level> <loadsPerMinute> <presetId> [deniedId]` | no |
| `insighttest` | Odin 2 fork (`aumu ODIN WAWA`) | `build/testhost/insighttest [perClass]` | no |
| `controlstest` | Odin 2 fork (`aumu ODIN WAWA`) | `build/testhost/controlstest [perClass]` | no |
| `qscontrols` | QEngine (`aumu QSCd PCrt`), an Audio Unit v3 | `build/testhost/qscontrols [program ...]` | no |
| `markertest` | an installed Audio Unit v2 (or a v3 that loads in process) that speaks PresetRelay with two presets; opt-in, `make marker-test` (default `aumu ODIN WAWA`; `--allow-no-marker` for a plugin that writes none; `--expect-name` also requires the preset name, spec E.5) | `build/testhost/markertest [<type> <sub> <mfr>] [--allow-no-marker] [--expect-name]` | no |
| `hosttest` | `PRTestAU` installed (`dev/testplugin/build.sh`, `dev/test-plugins.sh install`) | `build/testplugin/hosttest [inproc|outproc]` | no |
| `hosttest3` | `PRTestAUv3` installed (`dev/testplugin/v3/build.sh`, `dev/test-plugins.sh install`) | `build/testplugin/hosttest3` | no |
| `blobtest` | `PRTestAUv3` installed | `build/testplugin/blobtest` | no |

"Standalone" means it needs no plugin and no network and is what CI runs. The others load a plugin through the system's Audio Unit
registry; a plugin that is not installed makes the test report that it cannot instantiate it.
