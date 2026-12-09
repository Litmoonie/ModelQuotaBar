# ModelQuotaBar — Agent Context

Local macOS menu bar app (Swift 6, macOS 13+, AppKit, no dependencies) showing
Codex and Claude quota plus DeepSeek balance. Current release: **v0.3.1**.

## Layout

| Path | Role |
|---|---|
| `Sources/ModelQuotaCore/RateLimitReader.swift` | Reads Codex `payload.rate_limits` events from `~/.codex/sessions/**/*.jsonl`. Tail-first scan, then append-only incremental reads, cached per file (inode + mtime + size). |
| `Sources/ModelQuotaCore/ClaudeQuota.swift` | `--capture-claude-quota`: receives Claude Code status-line JSON on stdin, merges per window into `~/Library/Application Support/ModelQuotaBar/claude-quota.json` under a `flock` on `claude-quota.lock`. |
| `Sources/ModelQuotaCore/QuotaFormatting.swift` | Menu value strings and reset countdowns. |
| `Sources/ModelQuotaCore/DeepSeekBalanceClient.swift` | `GET https://api.deepseek.com/user/balance`, CNY only. |
| `Sources/ModelQuotaBar/ModelQuotaBarApp.swift` | App entry, CLI flags, 10 s refresh timer, single reused `NSMenu`, `--self-test`. |
| `Sources/ModelQuotaBar/DeepSeekMenuSupport.swift` | DeepSeek key in Keychain (`io.github.litmoonie.modelquotabar`), menu state. |
| `Tests/ModelQuotaCoreTests/` | XCTest suite. |
| `Scripts/package-app.sh` | Builds `dist/ModelQuotaBar.app`; `MODELQUOTABAR_VERSION`, `MODELQUOTABAR_BUILD`, `MODELQUOTABAR_SIGNING_IDENTITY`. |

## Commands

```bash
swift build -c release
swift test
Scripts/package-app.sh
dist/ModelQuotaBar.app/Contents/MacOS/ModelQuotaBar --self-test
dist/ModelQuotaBar.app/Contents/MacOS/ModelQuotaBar --print-snapshot
```

## Behavior that must be preserved

**Claude snapshot merge** (`ClaudeQuota.merge`), per window:
1. Drop incoming windows that are invalid (non-finite, `resets_at <= 0`) or already expired.
2. Missing incoming window keeps the stored one (inputs may carry only one window).
3. Same window (`resets_at` within 60 s): keep the higher `used_percentage`.
4. Newer `resets_at` replaces; older is ignored.
5. Nothing accepted: do not write (no empty snapshots; `capturedAt` unchanged).
6. Usage is clamped to 0...100 before storing.

Reason: several Claude Code sessions run the status line concurrently, and idle
sessions re-emit stale `rate_limits`. Overwriting caused the old `CC --` bug.

**Display**: an expired Claude window shows `100% (reset)`; Codex inferred reset
shows `99% (reset)` (mirrors the official Codex app). Missing window: `--`.
Status bar title: `Codex 72%` without Claude, `CX 72 · CC 58` with Claude.
Countdowns appear only in the menu.

**Codex reader**: assumes session logs are append-only and chronological.
An unterminated last line is parsed but never counted as consumed. A file whose
size shrinks or whose inode changes is rescanned from the tail.

## Rules for agents

- **Never write the real snapshot** in `~/Library/Application Support/ModelQuotaBar/`
  while testing. `FileManager.homeDirectoryForCurrentUser` ignores `$HOME`, so
  overriding `HOME` does not isolate anything. Pass explicit temp URLs instead.
- Do not run the real binary with `--capture-claude-quota` for testing.
- `dist/ModelQuotaBar.app` is what the user's `~/.claude/settings.json` status
  line executes: rebuilding it changes live behavior immediately.
- Do not modify `~/.claude/settings.json`.
- Add or update XCTest cases for any change in `ModelQuotaCore`; keep `--self-test` passing.
- Keep README.md and PRIVACY.md in sync with behavior (storage paths, network access).
- Bump the version in `Scripts/package-app.sh` for releases; tag `vX.Y.Z` (annotated).

## History

- v0.3.1 (2026-12-09): fixed frequent `CC --` (per-window merge, inferred reset,
  clamping, no empty snapshot, file lock); incremental Codex log reading
  (312 MB real logs: 72 ms → 18 ms first read, near-zero afterwards); menu reset
  countdowns and Claude snapshot age; XCTest target.
- v0.3.0: Claude quota via status-line capture.
- v0.2.x: Codex quota and DeepSeek balance.
