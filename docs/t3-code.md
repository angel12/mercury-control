# Control T3 Code by voice

Mercury connects to one T3 Code environment through its [outside-agent MCP server](https://github.com/pingdotgg/t3code/blob/main/docs/user/outside-agents.md). The desktop bridge that lets other clients observe Mercury is independent. You can leave it disconnected.

## Connect

1. In T3 Code, copy **MCP URL** from **Settings → Sharing & access**. In Mercury, open **Settings → MCP → T3 Code**. Paste the full URL ending in `/mcp` and choose **Check server** to inspect public OAuth metadata.
2. Choose **Connect read-only**. Choose **Read only** in the browser and return to Mercury. **Refresh tools** checks the grant and shows advertised tools. Some tools appear even when the grant cannot use them.
3. For writes, choose **Upgrade to supervised operations** and select **Supervised** in T3. A successful upgrade replaces the read-only grant. T3 controls which threads this grant can operate. For launches, set the provider instance and model under **Launch settings**, or leave both blank to use a project's configured default. Choose the project checkout or a new worktree and its base. Check the proposed values before confirming.
4. **Disconnect T3 Code** cancels local work, removes the Keychain entry and requests revocation. If the server cannot be reached, revoke the session in T3 Code’s **Sharing & access** settings. Disconnect and sign in again to renew expired access or change servers.

Mercury accepts HTTP or HTTPS loopback addresses on `localhost`, `127.0.0.1` and `[::1]`, plus HTTPS T3 Connect hosts directly under `t3coderelay.com`. Relay connections send OAuth and MCP traffic over the network. Use only your own trusted server. Mercury pins authorization endpoints to the supplied origin, refuses HTTP redirects on API calls, uses S256 PKCE with a temporary local browser callback and saves the grant in macOS Keychain. T3 uses the same operate scope for multiple access levels. Select Supervised in the browser. Mercury checks the returned scopes and requests supervised launches.

## Commands

Say “Mercury” before each example in always-on mode. In hold-to-talk mode, hold the hotkey and omit the wake word. Use the names shown in T3. Matching ignores case and punctuation. For duplicate names, repeat the command with “in Project Name” or replace the ambiguous name with “ID” and the displayed eight-character prefix.

| Say | Result |
| --- | --- |
| Which agents need my attention? | Show blocked and failed threads plus counts of running and completed work. |
| T3 projects | List active projects in the connected environment. |
| T3 threads in Mercury Control | Show thread titles and progress in that project. |
| T3 status Build in Mercury Control | Check one thread's status, provider and model. |
| T3 read Build | Read aloud the most recent assistant message among ten recent items, up to 2,000 characters. The microphone pauses during playback. Choose Dismiss to stop reading. |
| T3 open Build | Open the matching local project folder in Finder if available. |
| T3 send Build saying Run the unit tests | Start a new turn or queue it behind busy work. |
| T3 answer Build saying Blue | Answer one pending user question. Handle multiple questions and permission approvals in T3. |
| T3 launch Mercury Control saying Review the build scripts | Propose a new supervised thread. |
| T3 council Build saying Compare the two designs | Ask the target T3 agent to run its council workflow. Availability depends on that agent. |
| T3 stop Build | Propose interrupting the identified active top-level run. |

For a write, review the destination and exact text in the floating window. Say **“Mercury, T3 confirm”** within 45 seconds. A plain yes cannot approve it. Nearby voices or audio can issue spoken commands. Say **“Mercury, cancel”** or **“Mercury, stop task”** to drop a pending Mercury request. Cancellation cannot undo an operation already accepted by T3. To interrupt a running agent, use the separate confirmed T3 stop command.

Mercury resolves the names again, checks the environment, project and thread state, and consumes the review once. New output from the same running turn does not invalidate a review. Once dispatch begins, Mercury waits for the outcome even if you start speaking again. The server can still change between the final read and the write. Mercury never automatically repeats a write. After an uncertain launch it checks the original project and client request ID. An empty result can mean the launch is still in flight. Check T3 before repeating any uncertain request. Mercury never falls back to simulated keystrokes or host CLI commands.

## Privacy and limits

- T3 receives MCP requests including IDs and confirmed messages. Mercury reads thread metadata to prepare previews. Only an explicit read command speaks message content. The T3 panel keeps prompts out of Recent Actions and diagnostic logs.
- Optional notifications require macOS permission. While enabled, Mercury checks progress every 30 seconds and reports counts without titles or message text. A reconnect establishes a new baseline, so transitions during an outage can be missed. Re-enable monitoring after restarting Mercury or disconnecting.
- The tested MCP session negotiated protocol 2025-06-18 and did not advertise the events extension. Mercury uses polling. The installed desktop app did not register the MCP thread-link scheme. Mercury does not claim to select a specific desktop thread. A relay project folder may be unavailable locally.
- Mercury targets the connected environment. Linked machines, provider-owned subagents as write destinations, and direct external delegation are unsupported.

## Verification

Run `swift test --filter T3` for simulated MCP and voice-routing tests. Live tests are disabled by default. To check discovery only, set `MERCURY_T3_LIVE_URL` and run `swift test --filter T3LiveTests`, then choose Read only. To exercise writes, also set `MERCURY_T3_DISPOSABLE_PROJECT`, `MERCURY_T3_PROVIDER` and `MERCURY_T3_MODEL` and choose Supervised. This uses real provider capacity. It creates one test thread in the project checkout, waits for completion, sends a follow-up, interrupts that run and requests grant revocation. The test thread remains for inspection. If the process is interrupted, check the thread and revoke any remaining grant manually.
