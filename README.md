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
- Estimates Claude usage between those official values from the token counts of
  local Claude Code sessions, marked with `~`.
- Optionally reads DeepSeek account balance through the official `/user/balance` API.
- Stores the DeepSeek API key in macOS Keychain.
- Does not upload local Codex logs, Claude Code session files or prompt content.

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
`100% (reset)` in the menu until Claude Code supplies fresh data for that window
or, when an estimate is possible, is used on this Mac again (see
[Estimates](#estimates-between-official-values)).
The app reads the local snapshot every 10 seconds and merges updates from
multiple Claude Code sessions separately for each quota window. An update
replaces the stored values only when its session has received a new API
response since its previous update (its `cost.total_api_duration_ms` or
`cost.total_cost_usd` changed). Such an update is taken as is, even when it is
lower than the stored value: after a plan upgrade the same usage is a smaller
share of the new limit. A session is recorded the first time Claude Code runs
the status line for it, normally at session start before any response, so its
first response already counts; a session first seen with older rate limits may
be an idle one, so that update is only recorded. Updates without new
API activity, such as idle sessions re-running the status line with older
values, only fill a window that is missing or has already reset, and never
rewrite current values, so `Claude updated` in the menu shows when Claude Code
last confirmed the data. See the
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

The latest desktop sample is shown only when it is newer than the status-line
snapshot, and the menu then says `Claude updated 3m ago (desktop)`. Its value
replaces the snapshot's, also when it is lower. Older samples only help to
measure [estimates](#estimates-between-official-values). Samples contain
percentages but no reset times: within a window already known from the status
line, the known reset countdown is kept; otherwise the menu shows the
percentage without a countdown, and `100% (reset)` once a full window length
(5 hours or 7 days) has passed since the sample.

The desktop app records a sample when it launches and whenever it fetches
usage afterwards. It fetches in the background only for 24 hours after its
menu bar icon was **right-clicked**: each right-click (or `Refresh` in the menu
that opens) fetches at once and keeps the background poll running every 15
minutes (every 5 minutes for half an hour after the click), except while the
screen is locked or the Mac has been idle for 10 minutes. Without a recent
right-click the poll stays paused and samples are written only at launch, so
they are often hours old. A left-click, the app window, or its usage settings
page does not fetch. To keep desktop usage current, right-click the Claude
icon in the menu bar at least once a day. When the shown Claude data is more
than 30 minutes old and the desktop app has recorded samples, the menu shows
`Right-click the Claude menu bar icon to refresh` as a reminder.

When you also use Claude Code in a terminal, its status-line data is updated
after every response. This file is an internal format of the desktop app
(version 2 is supported) and may change without notice.

### Estimates between official values

Status-line data and desktop samples are official values, but they can be
minutes to days old. ModelQuotaBar adds an estimate of what Claude Code used on
this Mac since the last one, and marks every number that this changes with `~`:

```text
CX 72 · CC ~58
Claude 5-hour remaining ~58% · resets in 2h 28m
Claude updated 35m ago (desktop) · ~ estimated since
```

- Local use is read from the token counts in Claude Code's session files under
  `~/.claude/projects`, which terminal and desktop sessions both write. The files
  are read only, and only when official Claude data exists.
- Token counts are weighted by model and type, based on API list prices. Claude
  does not publish the real weights. During Claude's
  [holiday promotion](https://support.claude.com/en/articles/19096155-holiday-2026-usage-promotion)
  (December 21, 2026 to January 3, 2027) usage counts half.
- How many percentage points the weighted tokens are worth is measured from your
  own recent official values, so it follows your plan. There is no estimate until
  those values have risen at least twice, by 10 points (5-hour) or 5 points
  (weekly) in total, along with local use. Measuring starts over when the weekly
  percentage drops within a week, as it does after an upgrade to a higher plan.
- After a 5-hour window ends, the next one is assumed to start with the first
  use the app can see; its reset time is not shown. The weekly limit is assumed
  to reset at the same time every week.
- A new official value always replaces the estimate. `Claude updated` keeps
  showing the age of the last official value.

Estimates only see Claude Code on this Mac. Chat (also in the desktop app), other
devices and cloud sessions show up with the next official value. Sessions billed to
an API key or a cloud provider, and models that your plan bills to usage credits,
can be counted as if they used the plan.

If you use Claude Code only in the desktop app, keep right-clicking the Claude menu
bar icon once a day. Without status-line data the samples are the only official
values: the 5-hour estimate needs some that are at most 30 minutes apart, and the
weekly estimate ends 24 hours after the last one, because its reset time is unknown.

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
- Official Claude values are only as recent as the last terminal response or
  desktop app sample. Values marked with `~` are estimates: usually within a few
  points, but less accurate the longer ago the last official value is, and after
  Claude changes its limits or how a model counts, until measuring has caught up (see
  [Estimates](#estimates-between-official-values)).
- Only the 5-hour and the all-models weekly limits are shown. Per-model weekly
  limits that Claude may show for some plans are not available from either
  local source.
- DeepSeek balance requires a valid API key and network access to DeepSeek's official API.
- No prebuilt notarized app is currently provided.

## Privacy

See [PRIVACY.md](PRIVACY.md).

## License

MIT. See [LICENSE](LICENSE).
