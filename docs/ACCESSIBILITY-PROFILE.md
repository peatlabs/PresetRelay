# Accessibility profile: reaching a plugin that has no relay

Informative. This page used to be Appendix E.3 of the specification. It needs no relay call. The specification keeps only the `plugin.accessibilityProfile` flag (spec Appendix E.3).

**Finding.** Apple's out-of-process Audio Unit hosting drops the AU v2 custom property, but the plugin's accessibility tree still crosses into the host application. Some plugins' own interfaces expose a search box (`AXTextArea` titled "SEARCH", settable value) and result rows (`AXRow` titled with the exact preset name, action `AXPress`). Others expose a settable "Search" text field and a "Presets" list of rows whose focus can be set. A host can therefore search a plugin's browser and load a preset by name with nothing from the maker beyond what the interface already shows.

**Proposed profile** (informative, no relay call; the maker only sets accessibility titles, which also serves blind and low-vision users):
1. The browser's search field has accessibility title `Search` and **accepts a set value**, not only typed keys (one major sampler ignores a set `AXValue`, and real keystrokes froze its interface, so a host cannot search it).
2. Each result row carries the exact preset name as in `list` **on the row itself** (`AXTitle` or `AXValue`), not only in child elements. A named search field plus a list whose rows hold the preset names is the good pattern.
3. Performing the press action on a row **loads** that preset, the same as a double-click. Selection alone is not enough (in one player a press only selects the row, so a host has to press twice or send Return to the focused row, then confirm the load by watching the browser close).
4. Optionally, the current preset's name is on a static text titled `Preset`.
5. **The browser stays reachable after a preset loads.** Expose an action that shows the browser whatever is loaded (a press on the `Preset` text, or a button titled `Browser`). One player hides its browser after a load and the only way back is a double-click on the preset name, which has no accessibility action, so a host there opens a fresh instance for every preset.
6. **Setting the search value (or restoring a saved search) refreshes the results once the content is ready.** A host should not have to toggle a filter to get them. One player restored a saved search before its sound bank was ready and showed "0 results" until the bank's filter checkbox was pressed.
Anti-pattern: unnamed rows ("Row 1" with empty child groups, as in several commercial sample players, where a host cannot find the right row and the user has to pick the preset), a search field that ignores a set value, or a browser not exposed to accessibility. A plugin that follows the profile says so in `hello` as `plugin.accessibilityProfile:1` so a host need not probe. The schema accepts any integer of at least 1 and `relaycheck` accepts only 1, the only value defined.

**Host rules.** The host acts only on the user's explicit request (double-click on that preset), never in a bulk loop; respects `rate_limited` and `needs_authorization` if it also speaks the relay; and treats the plugin's interface as the maker's own: it uses what the maker exposes and never works around anything (section 8). This is not a replacement for `load`; it is how a host reaches plugins that have no relay.

**Saved filters.** A plugin that writes its browser filters to its own preferences when it closes can overwrite what a host just wrote there (one player did, with its bank filter, while closing). A host writes such preferences only after the old instance has closed, and clears leftover filters.

**Honest limits.** Depends on the plugin's interface staying the same between versions; fragile by nature; measured so far on two plugins (auto-loading worked in 5 tests on one of them). Several others expose unnamed rows (anti-pattern) or nothing.
