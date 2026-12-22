# Hermes Desktop and Mercury

Pair Mercury with one active Hermes Desktop machine and profile at a time.
This includes an already connected remote agent. Desktop owns the connection,
credentials and routing. Mercury cannot add a machine, reconnect it, switch
agents or enumerate every remote session. See [Phase 7](https://github.com/angel12/mercury-control/issues/94).

## Set up

1. Launch Hermes Desktop once. Open **Settings → MCP → Hermes Desktop** in the bundled Mercury app.
   Select **Install plugin in ~/.hermes/desktop-plugins**. This copies the
   bundled plugin into the default Hermes home and refuses to overwrite an
   existing folder. For a custom home, copy [plugin.js](../helpers/hermes-desktop/plugin.js)
   to `$HERMES_HOME/desktop-plugins/mercury/plugin.js` manually instead.
   For an upgrade, disable the old plugin and move its folder outside desktop-plugins before installing.
   Hermes grants disk plugins full app authority. Install only trusted code.
2. Select the machine and profile in Hermes Desktop and open a saved chat. Look for **Mercury** beside the chat
   input. If it is missing, run **Reload desktop plugins** in the command
   palette and check that Mercury is enabled in Plugins.
3. Select **Pair with Hermes Desktop** in Mercury. Enter the displayed code
   in the plugin within two minutes and verify the machine and profile. Choose **Pair remote machine** for a remote agent or **Pair** for local use. Treat this code as a
   secret. If you copied it, clear it from your clipboard.
4. Check the profile and chat ID suffix. If the dialog closes because focus
   changed, reopen it on the intended chat. Enter a unique spoken name such as **Research** and choose **Share current
   chat**. Repeat for up to 20 chats in the same profile. The plugin accepts
   English letters, digits and spaces. Avoid the words **to** and **saying**. Sharing a chat again replaces its name.
5. Say **“Mercury, list Hermes sessions”** or **“Mercury, Hermes open Research.”**
   Use the exact spoken name. The open command and **Focus** button focus
   the selected chat’s composer. For a different chat, Desktop prompts you to
   select it manually. The SDK cannot safely open a saved ID across machines
   without risking a different owner’s chat.

Use **Remove** in the plugin to revoke a chat. **Disconnect** on either side
clears sharing. Pair again after restarting, changing machine or profile, losing the connection, muting, locking
the screen or resetting listening settings. If Desktop assigns a new runtime ID on resume,
share the saved chat again. To uninstall, disconnect,
disable Mercury in Hermes and remove only the installed `mercury` plugin folder.

## Work with an agent

* Say **“Mercury, Hermes status Research”** for the last observed turn.
  Sharing starts with unknown status. Leave the chat shared while a turn starts
  and finishes in Desktop. **“Mercury, Hermes read Research”** plays up to
  8,000 characters of the latest observed complete reply. Use **Stop reading**
  to end playback. Historical replies are unavailable. Remote agents that
  omit the turn identifier (`admission_id`) leave status unknown and cannot
  support playback or reviewed follow-ups.
* Choose **Notify on future turn outcomes** for content-free completion,
  failure and interruption notifications. **“Mercury, which Hermes tasks need me?”**
  lists observed failures and interruptions. Handle pending questions, approvals
  and stopping a run in Desktop. The SDK does not expose enough information
  to identify these requests or interrupt a specific run safely.
* Choose **Enable reviewed sends** in the plugin for this pairing. With
  Research focused in the primary pane, idle and its composer empty after a completed live turn,
  say **“Mercury, Hermes send Research saying summarize the results.”**
* To start a separate task on the paired machine, open a blank primary chat
  in Desktop and say **“Mercury, Hermes start a task to review the tests.”**
  Share the new saved chat separately to track future turns.
* Check the machine, profile, model, directory and exact text in Desktop.
  Click **Send follow-up** or **Start task** within 45 seconds, or decline.
  An approved prompt may reach a network provider and trigger agent tools.
  **“Mercury, Hermes cancel”** cancels pending work only. Dispatch to the composer
  does not prove acceptance or delivery. Check Desktop before repeating a request, especially
  after a disconnect. Desktop can queue an approved message for later
  delivery, even after Mercury disconnects. Cancel queued messages in Desktop.
  Mercury never retries automatically.

## Desktop-only boundary

Keep every Hermes action inside the Desktop app. Use the public Desktop plugin
SDK for the focused conversation and navigation. Do not use gateway RPCs,
HTTP, CLI execution, UI typing, private stores or renderer debugging as a
Mercury transport. Leave Desktop's own backend management to Desktop.

Mercury listens on an ephemeral IPv4 loopback port during pairing. Both
sides prove possession of the single-use secret using HMAC-SHA256 challenges.
This authenticates the code holder, not the identity of the installed binary.
There is no persistent credential. The WebSocket is local and unencrypted.
Use only on a trusted Mac. Mercury receives the machine and profile identifiers, aliases,
temporary keys and observed status. Only an explicit read request transfers
reply text to Mercury. The plugin keeps the mapping to stored and runtime IDs
in memory and checks the selected owner before focusing the composer. Sharing is enforced by the plugin, not a
server-side grant. The SDK has no verified read-only enumeration of all
saved chats without gateway requests, so only explicitly shared chats appear.

## Capability check on 2026-12-21

The Mac app identifies as `com.nousresearch.hermes` and reports 0.0.0.
Its install stamp and Hermes Agent CLI 1.0.5 (2026.9.24) both identify
[commit e84079c39520](https://github.com/NousResearch/hermes-agent/tree/e84079c39520fd83a678a41cbeaab2c01dc4c114).
The [Desktop guide](https://github.com/NousResearch/hermes-agent/blob/e84079c39520fd83a678a41cbeaab2c01dc4c114/apps/desktop/README.md)
describes a shared local runtime and separate remote connections. A shared
history alone cannot prove which process owns a live turn.

| Surface | Evidence | Decision |
| --- | --- | --- |
| External MCP | Installed `hermes mcp --help` manages connections to other servers. No Desktop session server identified in the [integration guide][integration]. | No verified inbound MCP control. Leave Mercury's MCP bridge alone. |
| ACP | [Documented][acp] stdio server with persistence, resume and fork. `hermes acp --check` passed dependency and import checks. | Desktop ownership and delivery untested. |
| CLI | Help advertises profile selection, session listing, export by ID and resume by ID or title. | No evidence that resuming a transcript joins the live Desktop owner. Never fall back to a title. |
| HTTP API | [Documented rejection][api] of another surface's session ID with 409 permission_denied. | Unavailable for Desktop follow-ups. No live HTTP write attempted. |
| Shared gateway | [Public attach][integration] returns a single-use WebSocket ticket. [Local sessions][local] have logical IDs, submission IDs and receipts. | Excluded. An early disposable experiment exercised attach and continuation before the Desktop-only decision. Mercury must never connect to or configure a gateway. |
| Desktop links | Bundle registers `hermes:`. [Documented][desktop] `hermes://launch` only brings the app forward. | No verified session URL. Do not guess one. |
| Desktop plugin | [SDK][sdk] exposes `host.openSession`, `host.newChat`, focused session state and addressed composer submission. | Selected for Desktop-only integration. No plugin installed in the user's profile. |

[integration]: https://github.com/NousResearch/hermes-agent/blob/e84079c39520fd83a678a41cbeaab2c01dc4c114/apps/docs/content/en/developer-guide/programmatic-integration.md
[local]: https://github.com/NousResearch/hermes-agent/blob/e84079c39520fd83a678a41cbeaab2c01dc4c114/apps/docs/content/en/developer-guide/gateway-local-sessions.md
[api]: https://github.com/NousResearch/hermes-agent/blob/e84079c39520fd83a678a41cbeaab2c01dc4c114/apps/docs/content/en/user-guide/features/api-server.md
[acp]: https://github.com/NousResearch/hermes-agent/blob/e84079c39520fd83a678a41cbeaab2c01dc4c114/apps/docs/content/en/user-guide/features/acp.md
[desktop]: https://github.com/NousResearch/hermes-agent/blob/e84079c39520fd83a678a41cbeaab2c01dc4c114/apps/docs/content/en/user-guide/desktop.md
[sdk]: https://github.com/NousResearch/hermes-agent/blob/e84079c39520fd83a678a41cbeaab2c01dc4c114/apps/docs/content/en/developer-guide/desktop-plugin-sdk.md

## Verify the integration

Run `node --test scripts/test-hermes-plugin.mjs` for simulated remote sessions
and `swift test --filter HermesDesktopTests` for the Mercury side.

On macOS, use a trusted, prepared Hermes source checkout at the revision above
with its committed Python environment, Node and Desktop dependencies installed.
Run from the Mercury repository.

```sh
probe="$PWD/scripts/check-hermes-desktop.py"
(
  cd "$HOME/.hermes/hermes-agent" || exit 1
  runtime=$(python3 -c 'from pathlib import Path; from pm.environments import project_python; print(project_python(Path.cwd()))') || exit 1
  PYTHONPATH=. "$runtime" "$probe" --live
)
```

This opens a temporary Electron development window. Let it finish without
interacting with it. The upstream Desktop test rig supplies a fresh home and
a loopback model modified to echo unique markers. The test builds the dev
entry point in a temporary directory and uses the rig's local renderer debugger
to exercise the public plugin SDK and inspect visible replies. Run only on a
trusted machine since local processes can access that debugger during the test.
The test installs the disk plugin only in the temporary home. It compiles
a Swift fixture using Mercury’s real connection implementation.

The test starts on a blank local/default draft. It targets the primary draft
with the SDK’s `new` address and submits one marker through
`host.composer.submit`, waits for the reply and captures the connection, profile,
stored ID and runtime ID. It addresses a second marker to that runtime ID,
checks identity again, pairs the plugin and shares the chat as Research.
A live turn establishes a baseline. The test declines a follow-up, approves
another and checks the reply at Mercury’s playback boundary without playing audio.
It approves a new task in a blank draft, verifies a distinct saved chat, then uses
the single-owner fixture to simulate manually selecting Research. It checks that its replies are intact. It removes the share before
disconnecting. A failed check stops the run without retrying a turn.

The live test uses a local development build and synthetic provider. Remote
routing is covered by simulated SDK events only. The packaged Hermes app,
physical speech, production providers and multiple simultaneous windows
have not been verified.
