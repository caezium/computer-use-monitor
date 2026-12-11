# Computer Use Monitor

A native macOS menu-bar app for seeing computer-use activity, reviewing local history, and stopping requests from integrated tools.

Screenshots use built-in example data. They illustrate the interface, not recorded agent tasks.

## Menu bar

The cursor icon stays in the macOS menu bar, with a purple dot while activity is detected. Its dropdown opens Activity and Settings, shows the apps being used, and lets you stop new requests from integrated tools.

![Native menu-bar icon with its activity dot](docs/images/menu-bar.png)

![Native menu-bar dropdown](docs/images/menu-bar-dropdown.png)

![Activity and local history](docs/images/activity.png)

## Activity descriptions

Existing tool-call titles appear as expandable steps, with the recorded actions underneath. Titles describe the agent's intended task; action results do not verify that the task succeeded. Calls without descriptions and independently observed activity keep their basic labels.

Reusing existing titles requires no additional generated text or model call. **Settings → Activity descriptions → Ask connected agents for additional narration** is off by default. When enabled, connected tools advertise an optional explanation field on their existing call, which can consume extra tokens and time. The integration announces tool-list changes; reconnect the client's computer-use integration if it does not refresh them automatically. Turning the setting off immediately stops accepting new narration, including from clients with an older tool schema.

## Coverage

| Source | What appears | Stop controls |
| --- | --- | --- |
| Integrated OpenAI computer-use runtime | Target app, action, result, existing step title, optional narration, and supplied thread identity; T3 thread titles and links where available | Blocks new requests through the integration |
| Shared OpenAI helper | Session activity, including activity outside the integration; target app and thread are unknown | Unavailable |
| Optional system input observer | Some posted clicks, keys, drags, and scrolls, with source/target processes where available | Unavailable |

This is not a complete system-wide audit. Browser automation, screen reads, and Accessibility operations can bypass the available signals. Posted input can also come from assistive software or input utilities, so it is labelled as an observation, not proof of an AI agent. Repeated input signals are grouped within one second.

The shared OpenAI notification is an implementation-specific signal and may change with runtime updates. Observation starts when a supported notification arrives; earlier activity cannot be reconstructed. Integrated stop controls do not stop unrelated tools or undo actions already sent.

![Observed activity with unavailable controls](docs/images/observed-activity.png)

## Paired Macs

1. On the Mac you want to monitor, open **Paired Devices** in the menu bar, choose **Share This Mac**, and copy a five-minute pairing code.
2. On the controlling Mac, choose **Pair a Mac…** and paste the code. The Macs connect directly over a shared IPv4 LAN or Tailscale.
3. Open the paired Mac’s menu to check reachability and current computer-use activity. **Stop Integrated Access** and **Stop Using** an app apply the same controls as the target Mac’s local menu. The target blocks new integrated requests until access is resumed.

Pairing uses a single-use code and an encrypted connection. Sharing starts off. **Stop Sharing This Mac** closes incoming access, and **Paired Controllers** lets you revoke access for an individual Mac. If a paired Mac’s address changes and its other saved route is unavailable, pair it again.

## History and settings

History survives quitting and restarting. The default retention is 30 days; choose 7 days, 90 days, or until cleared. Storage is capped at the latest 10,000 items while preserving in-progress activity. Unfinished intervals are marked interrupted after a restart, rather than presented as still active or successfully completed.

Only activity metadata is stored: app, action, source, thread identity/title/link, step identity/title, optional narration, times, and result. Raw screenshots, typed text, and prompts are not recorded. Agent descriptions can contain task details and follow the same local retention and erasure settings as other history. The local SQLite database is stored in `~/Library/Application Support/AccessBar/history.sqlite`, with owner-only access. The internal storage name is retained for compatibility.

Settings also include launch at login, opening Activity at startup, the menu-bar indicator, and independent detection toggles. System input detection is off by default and requires macOS Input Monitoring permission. Disabling history storage erases saved history after confirmation; current activity remains in memory until quit. If erasure fails, the app reports the error and keeps saving paused. It retries before turning saving back on and when the app restarts. Only activity that starts after saving resumes is recorded.

![Settings](docs/images/settings.png)

## Build and run

Requires macOS 14 or later and Xcode Command Line Tools.

```sh
zsh build.sh
open "$HOME/Applications/Computer Use Monitor.app"
```

Choose **Open Activity…** or **Settings…** from the menu-bar menu. The build is locally ad-hoc signed.

For integrated OpenAI controls, a compatible ChatGPT computer-use runtime and the `unified-computer-use` plugin must already be installed. Configure the client's `cua_repl` MCP server to run `/Applications/ChatGPT.app/Contents/Resources/cua_node/bin/node` with `~/Applications/Computer Use Monitor.app/Contents/Resources/runtime/launch-cua.mjs` as its argument, expanding `~` to an absolute path. In T3 Code, use its MCP settings rather than editing configuration files directly. Restart the MCP connection after changing it.

The launcher preserves the original runtime and its authorization flow, adding metadata reporting and stop checks. Requests through this integration fail closed when the monitor is unavailable. `COMPUTER_USE_MONITOR_SOURCE` can supply a client label; otherwise the source is labelled generically, with T3 attribution added only when a thread can be resolved. This integration has been exercised with T3/Codex; other clients need their own validation.

## Checks and example screenshots

```sh
node --test guard.test.mjs mcp-bridge.test.mjs
node --test runtime.test.mjs
"$HOME/Applications/Computer Use Monitor.app/Contents/MacOS/AccessBar" --self-test
node smoke.mjs
"$HOME/Applications/Computer Use Monitor.app/Contents/MacOS/AccessBar" --capture-examples ./docs/images
```

The screenshot command renders the actual native windows with isolated example data. It does not connect to automation services, read personal history, or enable live stop controls.

The runtime test checks the installed computer-use runtime with a synthetic trusted service and no computer access; it skips when that runtime is not installed.

Add `--include-menu-bar` to capture the real macOS status item and dropdown as well. This requires Screen Recording permission and briefly opens an example menu over a neutral backdrop. The capture is limited to the monitor’s own UI.
