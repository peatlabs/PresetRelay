# clap-to-manifest

**This tool loads the plugin and runs plugin code** (static initialisers, the CLAP entry point and the plugin's own preset-discovery code) with your user's rights. Run it only on a plugin you would install and run anyway.

Turns a CLAP plugin's preset-discovery output into a PresetRelay `manifest.json` (spec 4.1). A maker who already did the CLAP work gets a preset list for Audio Unit and VST3 hosts from one command, with no plugin code changes.

```
make clap-to-manifest        # needs CLAP_INCLUDE (the folder that holds clap/clap.h)
build/clap-to-manifest <plugin.clap> --id <plugin id> [--name <name>] [--provider <id>] [--out manifest.json] [--max <n>] [--allow-root <folder>]...
python3 tools/manifest.py check manifest.json
```

- macOS. It loads the plugin binary and calls only the entry point and the discovery factory; no plugin instance is created. Loading still runs the plugin's own code, as said above.
- The plugin does not choose which folders are read. A preset folder that the plugin declares is walked only when it lies under a folder you pass with `--allow-root` (links are resolved first). Other folders are named on stderr and skipped. The walk stops at 16 levels and 200,000 files.
- Text from the plugin is checked as UTF-8 before it is written. Ill-formed bytes become U+FFFD, control characters become spaces, and the tool refuses to write a manifest that is still not valid UTF-8. Plugins that print on load are silenced (their output goes to stderr).
- A bundle that holds several providers needs `--provider`; the tool lists them.
- Ids are `<location name>/<path relative to the location>[#<load key>]`. No absolute path is written. Names, creators, descriptions, soundpacks and features become `name`, `creator`, `description`, `pack` and `tags`; location flags give `origin` and `favorite`. CLAP has no category tree, so `categories` is left out.
- Review the result before shipping it: ids must stay stable once published, and `rights` are not guessed.
- The manifest is a snapshot of the folders at the moment the tool ran. Nothing updates it afterwards: presets the user saves later are missing until someone reruns the tool (a maker's installer or build step, or a host, on the machine that holds the presets). The `revision` changes when a rerun finds a difference, so a host can tell the file moved, but only after the rerun.
- For a list that stays current, including the user's own presets, the plugin answers live through a helper (levels 2 and up).

Measured on one installed CLAP: one provider gives 6,344 presets and the manifest passes `manifest.py check`.
