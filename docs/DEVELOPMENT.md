# Development

How to build, run, test, and change this app. Design background is in [ARCHITECTURE.md](ARCHITECTURE.md); this file is the working reference.

## Prerequisites

- macOS 14 or later.
- A Swift toolchain that can build for macOS 14+: Xcode (the project was developed with Xcode 27 / Swift 6.x, but nothing newer than Swift 5.9 language mode is required — `Package.swift` pins tools 5.9).
- Optional: an Apple Development signing identity in your login keychain (automatic if you use Xcode with an Apple ID). Without one, `build.sh` falls back to ad-hoc signing.
- To see real data you need your own sign-ins: `claude` (Claude Code), OpenCode with a ChatGPT login, and/or an OpenCode Go API key. The app reads whatever already exists; it does not create accounts.

## Layout

```
Package.swift                  SwiftPM manifest (executable + test target, macOS 14)
Info.plist                     Bundle metadata (LSUIElement agent app)
build.sh                       Build, sign, install to /Applications, launch
scripts/screenshot.sh          README screenshot capture (demo data)
Sources/AIUsageNotch/
  AppMain.swift                Entry point, AppDelegate, menu bar
  NotchPanel.swift             Geometry, panel, interaction state machine
  Views.swift                  Collapsed + expanded SwiftUI
  Providers.swift              Per-service HTTP clients and parsers
  Credentials.swift            Read-only credential access
  CredentialActions.swift      Explicit sign-in/out actions
  RefreshCoordinator.swift     Schedule, backoff, cache, alerts, settings
  Models.swift                 Snapshot types, fetch states, dates
  SettingsView.swift           Settings + onboarding windows
  Logos.swift                  Service logos as template images
Tests/AIUsageNotchTests/
  ParserTests.swift            Fixture tests for parsers and helpers
docs/
  screenshots/                 README images (demo data, not real accounts)
```

There are no third-party dependencies.

## Build, sign, install

```sh
./build.sh
```

What it does, step by step:

1. `swift build -c release`
2. Assembles `dist/AIUsageNotch.app` (binary + `Info.plist`)
3. Signs with the first Apple Development identity found by `security find-identity -v -p codesigning`, or ad-hoc (`-`) if there is none. Override with `SIGN_IDENTITY=<hash-or-name> ./build.sh`.
4. Quits any running instance, replaces `/Applications/AIUsageNotch.app`, launches it.

A stable signing identity matters more than it sounds: launch-at-login registration and the notification permission are tied to the app's code signature. Re-signing with a different identity makes macOS treat it as a new app — the login item drops and notifications re-prompt. Keep using the same identity.

Install location matters too. Login items register the app at its current path; running from `dist/` or `.build/` means the login item points at a folder you will eventually delete. Use `/Applications`.

For a quick compile check without installing: `swift build`. For tests: `swift test`.

Note: running the bare binary (e.g. `swift run`) skips the app bundle, so `LSUIElement` does not apply (a Dock icon appears) and login-item registration will not work. Always do final checks through `build.sh`.

## Environment variables

| Variable | Effect |
| --- | --- |
| `AIUSAGE_NOTCH_SCREENSHOT=expanded` | Demo data, panel pinned open, capturable by screenshots. For README captures. |
| `AIUSAGE_NOTCH_SCREENSHOT=collapsed` | Demo data, collapsed pill. Same as above. |

Screenshot mode sets `RefreshCoordinator.suppressFetches`, stops mouse polling from changing state, and skips onboarding. Demo values live in `seedSnapshotsForScreenshot()` in `RefreshCoordinator.swift` — keep them fake. Never commit a screenshot with real account numbers.

## Tests

```sh
swift test
```

`ParserTests` feeds recorded response shapes (values from live responses, no credentials) through each parser and checks window labels, percentages, thresholds, footnotes, and window classification. It also covers `NotchGeometry.wingWidth(forEnabledCount:)` and the `auth.json` dictionary mutation used by sign-out.

When a provider changes its response shape, update the fixture first, watch it fail, then fix the parser. Two shapes worth re-checking at that point:

- Claude windows carry both `utilization` and `utilization_precise` (0–100 scale). The precise value wins when present.
- ChatGPT windows must be classified by `limit_window_seconds` (18000 = 5h, 604800 = week), never by `primary_window`/`secondary_window` order — the order is not guaranteed... in practice primary is usually the short one, but do not rely on it.

## Provider reference

All three fetchers live in `Providers.swift`. Each returns a `ProviderSnapshot` and never throws to the caller; HTTP failures become `FetchState` values (mapping at the bottom of this section).

### Claude Code

- Endpoint: `GET https://api.anthropic.com/api/oauth/usage` — the same undocumented endpoint the `/usage` command uses.
- Headers: `Authorization: Bearer <access token>`, `anthropic-beta: oauth-2025-04-20`.
- Credentials: `Credentials.readClaude()` — `~/.claude/.credentials.json` if present, else the `Claude Code-credentials` Keychain item via `/usr/bin/security` (3s timeout). See ARCHITECTURE.md for why.
- Response fields used:
  - `five_hour`, `seven_day` — always shown when present ("Session · 5h", "Week · all models").
  - `limits[]` with `kind: weekly_scoped` — per-model weekly rows, labelled from `scope.model.display_name`. These take precedence over the legacy `seven_day_opus` / `seven_day_sonnet` fields, which are used only when no scoped limits are present (avoids duplicates).
  - `seven_day_oauth_apps` — shown as "Week · Claude Code only" when non-null (Max-style accounts).
  - `meter.warning` / `meter.critical` — become the snapshot's alert thresholds and colour breaks.
  - `extra_usage.is_enabled` — adds a footnote when on.
  - `resets_at` may be an ISO-8601 string; in `limits[]` it has also been seen as epoch seconds — the decoder accepts both.
- Plan label: `subscriptionType` from the credentials payload, capitalised ("Pro", "Max", …).
- Expiry: if `expiresAt` is in the past the fetcher returns `.expired` without a network call. The app never refreshes this token; `claude auth status` / any `claude` run does.
- Transport fallback: if Anthropic's edge answers 403 to URLSession, the client retries once via the system `curl` binary. In testing URLSession was accepted; the fallback is insurance, not the normal path.

### ChatGPT (Plus/Pro, via the Codex pool)

- Endpoint: `GET https://chatgpt.com/backend-api/wham/usage`.
- Headers: `Authorization: Bearer <access token>`, `ChatGPT-Account-Id: <account id>` when known.
- Credentials: `openai` entry in `~/.local/share/opencode/auth.json`, falling back to `tokens.access_token`/`account_id` in `~/.codex/auth.json` (written by `codex login`). The Codex file has no expiry field, so a dead fallback token surfaces as a 401 → `.expired`. If the OpenCode `expires` is in the past the fetcher returns `.expired` without calling.
- Response fields used:
  - `rate_limit.primary_window` / `secondary_window` — each has `used_percent`, `reset_at` (epoch seconds), `limit_window_seconds`. Labelled by window length (see Tests note above), sorted shortest first.
  - `code_review_rate_limit.primary_window` — "Code review · week" row when present.
  - `credits.has_credits` / `unlimited` / `balance` (string or number) — footnote.
  - `rate_limit_reset_credits.available_count` — footnote when > 0.
  - `plan_type` — plan label, capitalised.
- Some plans (e.g. higher Pro tiers) have no 5-hour window; missing windows are simply absent rows, never zeros.

### OpenCode Go

- Endpoint: `GET https://opencode.ai/inference/go/v1/usage` (documented at opencode.ai/docs/console/go).
- Headers: `Authorization: Bearer <api key>` from the `opencode-go` entry in `auth.json`, falling back to the `opencode` entry (the same workspace key written by `opencode auth login`).
- Response: `usage.rolling` (5h), `usage.weekly`, `usage.monthly`, each `{status, percent, resetsAt}`. `status: "rate-limited"` displays as 100%.
- HTTP 403 with an entitlement error means the key has no active Go subscription → `.noSubscription`.

### Error mapping

| Condition | FetchState | Shown as |
| --- | --- | --- |
| HTTP 401, or locally-known token expiry | `expired` | Stale/error with "open the provider app to refresh" |
| HTTP 403 (Go) | `noSubscription` | "No active OpenCode Go subscription for this key" |
| HTTP 403 (others, after curl retry for Claude) | `unreachable` | "Couldn't reach the provider" |
| HTTP 429 | `rateLimited` | Last-good values, stale, with reason; ≥300s cooldown |
| No credentials found | `signedOut` | "Not signed in" + Sign in shortcut |
| Claude API-key login | `apiKey` | "API-key sign-in — no plan limits to show" |
| Network/other | `unreachable` | "Couldn't reach the provider" |
| Previous data + any failure above | `stale` (+ `failureState`) | Last values, "Stale since HH:MM — <reason>" |

The coordinator owns the transitions; fetchers only report. `failureState` is the field to thank when a stale card names its reason.

## Refresh rules (do not casually change)

These exist because the Claude endpoint rate-limits aggressively:

- Claude: minimum 120s between polls, whatever the user setting says.
- Expanded-header refresh button and expand-triggered refreshes are subject to the same minimums.
- A 429 sets a persisted cooldown (`rateLimitedUntil.<kind>` in defaults, epoch seconds). No code path — manual refresh included — may fetch that provider during the cooldown. Success clears it.
- Relaunching the app is a fetch. If you are testing repeatedly, expect a 429 within a few launches; wait it out rather than adding retries.

## Screenshots

```sh
./build.sh                  # install first
./scripts/screenshot.sh     # writes docs/screenshots/{expanded,collapsed}.png
```

The script launches the installed binary directly (not via `open`, so the env var reaches it) with `AIUSAGE_NOTCH_SCREENSHOT`, waits for the expand animation to settle, and captures regions computed from the actual screen/notch geometry. Demo data only — see the env var note above.

## Troubleshooting

**A card says stale.** Read `failureState` in `~/Library/Application Support/AIUsageNotch/snapshots.json`. Most common: `rateLimited` (wait; check `defaults read com.ash.aiusagenotch rateLimitedUntil.claude` for the expiry epoch; deleting that key resets the cooldown — only do this if you are sure the window has passed), or `expired` for Claude (run any `claude` command once; the app picks up the new token on its next cycle).

**Manual refresh seems to do nothing.** If that provider is inside a 429 cooldown, that is intentional (see Refresh rules). The card's stale line names the reason.

**Keychain prompt appears.** Should not happen in normal use because reads go through `/usr/bin/security`. If you changed signing identity or moved the app, macOS may ask once; re-signing with the original identity (`security find-identity -v -p codesigning`) and reinstalling settles it.

**Panel does not appear.** Check the process is running (`pgrep -x AIUsageNotch`), that the app can anchor to a screen (the notched display if your Mac has one, otherwise the fallback pill below the menu bar on the main screen), and that the app was launched from `/Applications`. A second instance exits immediately by design (single-instance guard in `AppMain`).

**Login item missing after updates.** Registering requires the app to stay at one path with one signing identity. Delete stale entries under System Settings → General → Login Items, then toggle "Launch at login" in Settings again.

**Gatekeeper blocks first launch.** The app is signed for personal use, not notarized. Right-click → Open on first launch if macOS refuses. (`xattr -d com.apple.quarantine /Applications/AIUsageNotch.app` also works.)

**Usage numbers disagree with the official dashboards.** Double-check which value the dashboard shows: Claude's web settings page emphasises the all-models weekly window, while a Claude Code user can be blocked by a scoped or OAuth-apps window that the web page does not surface. The panel shows every window the endpoint returns. Note also that readings lag real usage by some seconds.

## Making changes: a checklist

1. Run `swift test` before and after.
2. If you touch parsing, add or update a fixture in `ParserTests` first.
3. If you touch the panel or views, capture screenshots (`scripts/screenshot.sh`) and look at them.
4. Verify with `./build.sh` (installed app), not `swift run`.
5. Do not commit `dist/`, `.build/`, or anything from `~/Library/Application Support/AIUsageNotch/`.
6. If behaviour changes, update ARCHITECTURE.md in the same commit.
