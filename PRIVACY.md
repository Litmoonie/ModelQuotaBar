# Privacy

ModelQuotaBar is designed as a local-only menu bar utility.

## Local Codex Data

For Codex quota display, the app reads local session log files under:

```text
~/.codex/sessions
```

It looks for `payload.rate_limits` entries and uses those values to display:

- Codex 5-hour quota.
- Codex weekly quota.

The app does not upload Codex logs, prompt text, completion text, or session files. It does not read `~/.codex/auth.json`, and it does not call private OpenAI or Codex APIs.

## Local Claude Data

Optional Claude integration receives JSON from a user-configured Claude Code
status-line command. It stores only the 5-hour and weekly usage percentages,
their reset times, and the time of capture in a local snapshot at
`~/Library/Application Support/ModelQuotaBar/claude-quota.json`.
The app does not persist the full status-line input, read Claude credentials,
or make network requests to Claude.

The app also reads the Claude desktop app's local usage history at
`~/Library/Application Support/Claude/plan-usage-history.json`. It uses only the
latest sample's 5-hour and weekly usage percentages and sample time, keeps them in
app memory, and never writes to or copies that file. The organization ID in the
file is ignored.

## DeepSeek Data

DeepSeek balance display is optional.

If you provide a DeepSeek API key, the key is stored in macOS Keychain. The app uses the key only to call:

```text
GET https://api.deepseek.com/user/balance
```

The app displays the returned CNY balance. It does not scrape DeepSeek webpages, track token usage, or estimate spending from local client logs.

The Keychain service name is `io.github.litmoonie.modelquotabar`.

## Network Access

The Claude integration makes no network requests. The app's only network
request is the optional DeepSeek balance query described above.

## Data Storage

- Codex quota values are read from existing local logs and kept only in app memory.
- Claude quota snapshots are stored in `~/Library/Application Support/ModelQuotaBar/claude-quota.json`.
- Claude desktop usage samples are read from the desktop app's own file and kept only in app memory.
  An empty `claude-quota.lock` file in the same directory coordinates concurrent updates.
- DeepSeek API key is stored in macOS Keychain.
- The app does not create a local database.
- The app does not send analytics.

## Non-Affiliation

ModelQuotaBar is an unofficial project and is not affiliated with OpenAI, Codex, DeepSeek, Anthropic, or any other model provider.
