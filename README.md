# ModelQuotaBar

A local macOS menu bar monitor for AI model quotas and account balances.

With Codex alone, the menu bar shows:

```text
Codex 99%
```

With Claude enabled, both 5-hour quotas appear in the menu bar:

```text
CX 72 · CC 58
```

The menu includes weekly quotas, reset countdowns, and the latest Claude snapshot time:

```text
Codex 5-hour remaining 72% · resets in 41m
Claude 5-hour remaining 58% · resets in 2h 28m
Codex weekly 82% · resets in 5d 2h
Claude weekly 85% · resets in 3d 18h
Claude updated 3m ago
DS balance ¥32.15
Refresh
Quit
```

This is an unofficial tool. It is not affiliated with OpenAI, Codex, DeepSeek, Anthropic, or any other model provider.

## Features

- Reads Codex quota data from local Codex session logs under `~/.codex/sessions`.
- Shows Codex 5-hour quota in the macOS menu bar.
- Shows Codex weekly quota in the menu.
- Optionally shows Claude subscription quota alongside Codex, from Claude Code
  status-line data and the Claude desktop app's local usage samples.
- Optionally reads DeepSeek account balance through the official `/user/balance` API.
- Stores the DeepSeek API key in macOS Keychain.
- Does not upload local Codex logs or prompt content.

## Requirements

- macOS 13 or newer.
- Swift 6 toolchain.
- Local Codex session logs at `~/.codex/sessions` for Codex quota display.
- Optional DeepSeek API key for DeepSeek balance display.

## Build

```bash
git clone https://github.com/Litmoonie/ModelQuotaBar.git
cd ModelQuotaBar
Scripts/package-app.sh
```

The packaged app is created at:

```text
dist/ModelQuotaBar.app
```

Run it with:

```bash
open dist/ModelQuotaBar.app
```

The package script uses ad-hoc signing. This is enough for local builds, but downloaded builds may still be blocked by macOS Gatekeeper unless they are Developer ID signed and notarized.

For a stable signing identity across rebuilds, package with the same
Apple or local code-signing certificate each time:

```bash
MODELQUOTABAR_SIGNING_IDENTITY="Apple Development: Your Name" Scripts/package-app.sh
```

## Claude Setup

With Claude Code signed in to an eligible Claude subscription, add the
following `statusLine` entry to your existing `~/.claude/settings.json`.
Replace the example path with the absolute path to your packaged app.

```json
{
  "statusLine": {
    "type": "command",
    "command": "'/absolute/path/to/ModelQuotaBar.app/Contents/MacOS/ModelQuotaBar' --capture-claude-quota"
  }
}
```

If you already have a status line, keep it and have its script forward the
same stdin JSON to the command above as well. The capture command is silent.

After Claude Code receives an API response, the menu bar can show
`CX 72 · CC 58` (both 5-hour remaining percentages). The menu uses full names
and includes weekly percentages and reset countdowns for active windows.
A missing window shows `--`. Once a known
window reaches its reset time, the app infers 100% remaining and labels it
`100% (reset)` in the menu until Claude Code supplies fresh data for that window.
The app reads the local snapshot every 10 seconds and merges updates from
multiple Claude Code sessions separately for each quota window. Idle sessions
that repeat unchanged data do not rewrite the snapshot, so `Claude updated`
in the menu shows when the quota data last changed. See the
[Claude Code status-line documentation](https://code.claude.com/docs/en/statusline#rate-limit-usage).

To disable the integration, remove the capture command from your status line and
delete `~/Library/Application Support/ModelQuotaBar/claude-quota.json`.

### Claude desktop app

Claude Code sessions inside the Claude desktop app do not run the status line,
and neither does regular chat. To cover that usage, ModelQuotaBar also reads
(read-only) the desktop app's local usage samples at:

```text
~/Library/Application Support/Claude/plan-usage-history.json
```

A desktop sample is used only when it is newer than the status-line snapshot,
and the menu then shows `Claude updated 3m ago (desktop)`. Samples contain
percentages but no reset times: within a window already known from the status
line, the known reset countdown is kept; otherwise the menu shows the
percentage without a countdown, and `100% (reset)` once a full window length
(5 hours or 7 days) has passed since the sample.

In practice the desktop app records a sample shortly after it launches and
rarely afterwards: its background poll pauses after about 15 minutes unless
its usage tray was opened within the last 24 hours. Opening the usage page in
the app window was not observed to record a new sample, while quitting and
relaunching the desktop app (Quit, not just closing the window) did. When you
also use Claude Code in a terminal, its status-line data stays the more
current source. This file is an internal format of the desktop app (version 2
is supported) and may change without notice.

## DeepSeek Setup

If the menu shows:

```text
DS balance Set API Key
```

click that row and enter a DeepSeek API key. The key is stored in macOS Keychain under this app's service name.

DeepSeek balance is fetched from:

```text
GET https://api.deepseek.com/user/balance
```

The app only displays CNY balance. It does not track DeepSeek usage or scrape the DeepSeek usage webpage.

## Debug

Run the regression tests from the project directory:

```bash
swift test
```

Print the latest local Codex quota snapshot:

```bash
dist/ModelQuotaBar.app/Contents/MacOS/ModelQuotaBar --print-snapshot
```

Run built-in self checks:

```bash
dist/ModelQuotaBar.app/Contents/MacOS/ModelQuotaBar --self-test
```

## Limitations

- Codex quota data comes from local session logs, not a public Codex quota API.
- If Codex updates quota server-side before writing a new local `rate_limits` event, ModelQuotaBar may temporarily lag behind the official Codex app.
- If Codex changes its local log format, the parser may need an update.
- Claude desktop app usage is picked up only when the desktop app has recorded a
  recent usage sample (see [Claude desktop app](#claude-desktop-app)).
- DeepSeek balance requires a valid API key and network access to DeepSeek's official API.
- No prebuilt notarized app is currently provided.

## Privacy

See [PRIVACY.md](PRIVACY.md).

## License

MIT. See [LICENSE](LICENSE).
