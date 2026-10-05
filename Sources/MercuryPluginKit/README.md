# Writing a Mercury Control plugin

A plugin adds voice commands, and optionally windows on every workspace, to Mercury Control.
Today plugins are compiled in; later they will load from a Plugins folder with this same API.

1. Add a target under `Sources/Plugins/<Name>/` that depends on **`MercuryPluginKit` only**.
2. Conform a type to `MercuryPlugin`:
   - `id` — stable, lowercase ("aerospace"). `displayName` — shown in messages.
   - `triggerWords` — you're only asked to parse phrases containing one of these.
   - `verbs` — first words the mishearing fixer may sound-match to ("Joan" → "join").
   - `parse(_:)` — synchronous, no I/O. Return a `PluginCommand` (plain strings) or nil.
     `Utterance.rawWords` keeps articles; `words` is the core's article-free view.
   - `perform(_:host:)` — do the work; return `.done`, `.refused` (nothing tried) or `.failed`.
     You get 5 seconds. The app shows the result and handles status and latency.
   - `windowProvider` — optional; see `WindowProvider`.
3. Add it to `Sources/MercuryControl/BuiltInPlugins.swift` (earlier = higher priority) and to
   `MercuryControl`'s dependencies in `Package.swift`.

Order: core fixed phrases ("stop", "scroll down") → dictation → plugins → core catch-alls
("switch to <app>", clicking on-screen labels). A claim on the words as spoken beats a claim on a
mishearing-corrected retry; between plugins, priority decides and the conflict is logged.

See `Sources/Plugins/AeroSpace/` for a complete example.
