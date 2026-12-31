# Architecture

AI Usage Notch is a small native macOS app. One process, no server, no third-party dependencies. It draws a panel over the camera notch, reads usage from three providers, and refreshes in the background.

Source is in `Sources/AIUsageNotch/`. This document describes the moving parts and the constraints behind them.

## Pieces

| File | Job |
| --- | --- |
| `AppMain.swift` | Entry point, app delegate, status item and menu, Settings/onboarding windows |
| `NotchPanel.swift` | Notch geometry, the panel window, hit-testing, hover/click/pin state machine |
| `Views.swift` | SwiftUI: collapsed rings, expanded panel, provider cards |
| `Providers.swift` | One client per service: HTTP request, response parsing, error mapping |
| `Credentials.swift` | Read-only access to stored sign-ins |
| `CredentialActions.swift` | Explicit user-requested sign-in/out actions, sign-in presence checks |
| `RefreshCoordinator.swift` | Refresh schedule, per-provider backoff, on-disk cache, notifications, settings state |
| `Models.swift` | Snapshot/window types, fetch states, date helpers |
| `SettingsView.swift` | Settings window and first-run onboarding |
| `Logos.swift` | Service logos (Simple Icons SVGs) as template images |

## The panel

There is no notch API on macOS. The app fakes it with an `NSPanel`:

- Borderless, transparent, no shadow, `.nonactivatingPanel` so it never steals keyboard focus.
- Window level `.statusBar`, so it floats over normal windows but under system alerts.
- `collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary]` — visible on every Space and in fullscreen, and it does not slide around during Space switches.
- `sharingType = .none` — excluded from screenshots and screen sharing. Screenshot mode (see DEVELOPMENT.md) temporarily switches this to `.readOnly`.
- `LSUIElement` in the bundle: no Dock icon. The menu-bar gauge icon is the visible anchor for quitting and settings.

The panel frame is a fixed, generous rectangle (548×560pt) anchored to the top-centre of the notch. Inside it, a SwiftUI shape animates between the collapsed size and the expanded size. Keeping the window static avoids AppKit window animation fighting the SwiftUI spring.

### Geometry comes from NSScreen, every time

Nothing about the notch is hardcoded. `NotchGeometry.resolve()` reads:

- `safeAreaInsets.top` — notch height,
- `auxiliaryTopLeftArea` / `auxiliaryTopRightArea` — the menu-bar strips either side of the camera; the notch width is the screen width minus both.

It prefers the first screen with a nonzero top inset (the notched display, on any Mac that has one) over `NSScreen.main`, because "main" changes with keyboard focus once an external monitor is attached. On `didChangeScreenParametersNotification` the geometry is recomputed and the panel repositioned.

If no screen has a notch, the fallback is a pill centred just below the menu bar.

### The collapsed pill is not centred — deliberately

The rings live in a left wing beside the camera. The visible collapsed rect is therefore asymmetric: `notchRect` extended left by the wing width (0pt with rings hidden or no services enabled; otherwise rings + gaps + padding that matches the vertical centering, so the gap around each ring is uniform — 38/68/98pt for one/two/three rings on a 38pt notch). The pill's left edge is a semicircle (`notchHeight/2` radius) concentric with the leftmost ring, so the curve follows the ring at that same uniform distance instead of crowding it.

`RootView` offsets the shape within the panel so its left edge lands exactly on that rect. Centre-aligning instead would shift the pill right by half the asymmetry and push rings underneath the physical bezel, where the display cannot draw. This was a real bug once; the offset is computed from `panelFrame().minX`, not assumed.

### Hit-testing

The panel window is much larger than the visible shape, and the unused area must not eat clicks meant for the menu bar or windows below. `PassthroughHostingView` overrides `hitTest` and only returns a view when the pointer is inside the currently visible rect (collapsed pill or expanded card, supplied by the controller). Everything outside falls through.

## Interaction states

Two booleans: `isExpanded`, `isPinned`.

| State | How you get there | How you leave |
| --- | --- | --- |
| Collapsed | Launch, mouse leaves the card, click outside while pinned | Hover the pill, click it |
| Expanded, unpinned | Hover (polling, below) | Mouse leaves the card plus a 14pt hysteresis margin for ~240ms |
| Expanded, pinned | Click the notch strip, click the wings, or the pin button | Click the strip/pin again, click anywhere outside, Esc is not supported (below) |

Hover is detected by polling `NSEvent.mouseLocation` every 80ms. Polling needs no permissions; global event monitors for mouse movement are unreliable without Accessibility access. The cost is a timer waking the run loop ~12 times a second doing two rectangle checks — noticeable only in profilers.

Click-outside-to-close while pinned uses two mechanisms: a global mouse-down monitor, and a fallback that watches `pressedMouseButtons` edges during polling (press starts outside the visible rect → close). The fallback matters because global monitors can be silently unavailable depending on permissions.

Clicking the physical notch strip is intercepted in the hosting view's `mouseDown` before SwiftUI sees it: collapsed → expand pinned, expanded → toggle pin. The menu-bar areas in the wings are covered by a SwiftUI tap gesture on the collapsed view.

Esc-to-close is intentionally not implemented. A non-activating panel does not receive key events, and a global keyboard monitor requires an Accessibility grant — a permission prompt for one shortcut was judged not worth it.

## Data flow

```
credentials (Keychain / auth.json, read-only)
      |
      v
Providers.fetch()  -- one independent async call per service -->
      |
      v
RefreshCoordinator -- state per service, backoff, cache, alerts -->
      |
      +--> views (rings, cards, menu-bar %)
      +--> ~/Library/Application Support/AIUsageNotch/snapshots.json
      +--> notifications
```

Each provider fetch returns a `ProviderSnapshot` (`Providers.swift`), whatever happened: live data, or an empty snapshot tagged with a `FetchState` (`live`, `stale`, `signedOut`, `expired`, `apiKey`, `noSubscription`, `rateLimited`, `unreachable`). Fetchers do not throw; the coordinator decides what to show.

Rules in the coordinator:

- Providers are independent. One failing never blanks the others.
- On failure with previous data on hand, the old windows stay on screen with `state = .stale` and `failureState` recording *why* (so the card can say "rate-limited" instead of a generic stale message).
- The cache file stores snapshots only — never credentials. It is loaded at launch so the panel has last-known values immediately, marked stale.
- Disabled services are removed from snapshots, are never fetched, and are filtered out of the cache on save.

## Refresh schedule and rate limits

- Background loop: fetch, sleep `refreshInterval` (Settings: 2, 5, or 10 minutes; default 2).
- Claude floor: Claude is never polled more often than every 120s, whatever the setting.
- Expand and wake also trigger refreshes, subject to the same per-provider minimums.
- On HTTP 429: cooldown of at least 300s (or `Retry-After` if longer). This cooldown is a hard block — forced/manual refresh does not bypass it, because re-hitting the endpoint inside the window extends the punishment. The expiry is persisted in defaults (`rateLimitedUntil.<kind>`) so a relaunch during the window does not immediately re-hit the endpoint.
- On other failures: retry on the normal cadence, keep showing last-good values as stale.

Anthropic's usage endpoint is the touchy one: in testing it started returning 429 after a handful of requests inside ~90 seconds and kept refusing for minutes. The 2-minute cadence is fine for one user; bursts from relaunches and manual refreshes are what trip it.

App Nap and Low Power Mode can throttle timers for a background agent app. Mitigations: refresh on wake/unlock, refresh on expand. Values can still lag behind a sleeping Mac — that is expected.

## Credentials

Reading is read-only. The app never refreshes, rotates, or writes tokens during normal fetching; the owning app (Claude Code, OpenCode) does that. Expired tokens show as stale until the owning app runs again.

Where each sign-in lives on disk:

| Service | Source | Notes |
| --- | --- | --- |
| Claude Code | Keychain item `Claude Code-credentials`, or `~/.claude/.credentials.json` on older versions | Read via `/usr/bin/security find-generic-password -w` (see below) |
| ChatGPT | `openai` entry in `~/.local/share/opencode/auth.json` (`access`, `accountId`, `expires`), falling back to `tokens.access_token`/`account_id` in `~/.codex/auth.json` | Written by OpenCode's ChatGPT login, or by a `codex login` browser sign-in — both are reused, so either browser flow works |
| OpenCode Go | `opencode-go` entry (`key`) in the same `auth.json`, falling back to the identical `opencode` entry | A workspace API key; the `opencode` entry is what OpenCode's own browser sign-in (`opencode auth login`) writes, so an existing browser sign-in is reused instead of asking for the key again |

The `security` command is used for the Keychain item on purpose: Claude Code rewrites the item's access list on every token refresh, so a direct Keychain read from this app would produce an "allow access" prompt roughly daily. The `security` tool is already on the item's access list, so reads are silent. The read runs with a 3-second timeout so an unexpected prompt cannot hang a refresh.

API-key Claude logins have no plan limits to query. They are detected via `primaryApiKey` in `~/.claude.json` and shown as such instead of an error.

### Writes happen only on explicit user action

Sign out / connect actions in Settings (and only there) mutate credentials:

- Claude sign out: `claude auth logout` first (official CLI owns cleanup); fallback deletes the Keychain item and credentials file, and strips `primaryApiKey` from `~/.claude.json`.
- ChatGPT sign out: removes the `openai` entry from `auth.json` and the `tokens` from Codex's `auth.json` (both are read paths now, so both must clear or sign-out would silently snap back).
- OpenCode Go connect/sign out: sets/removes the `opencode-go` entry; if the `opencode` entry holds the same key it is removed too (it's the same credential under the second provider id — leaving it would resurrect the sign-in via the fallback read).
- Sign-in flows for all three providers open Terminal on the provider's own login command (`claude auth login`, `codex login`, or `opencode auth login` — the last is Go's browser sign-in and stores the key itself). The app does not handle OAuth itself. Go's Settings row also keeps a paste-a-key fallback, with a Paste button that fills the field from the clipboard (Cmd+V into the secure field proved unreliable in that window); expired Claude/ChatGPT sign-ins get a direct "Sign In…" button instead of forcing sign-out first.

Before `auth.json` or `~/.claude.json` is rewritten, a copy is saved next to it as `<file>.aiusagenotch-backup`, and the original file permissions are preserved. The dictionary mutation itself is a pure function (`CredentialActions.mutated`) covered by tests, so other providers' entries cannot be clobbered by accident.

## Notifications

At 80% and 100% of a window (or at the provider-supplied warning threshold — Claude sends one in its `meter` field). Once per window per reset cycle: the dedup key in defaults is `<kind>.<window label>.<reset timestamp>.<threshold>`, so a reset starts a fresh cycle. Disabled services never notify.

## Settings storage

Everything user-facing lives in `UserDefaults` (domain: the bundle id):

| Key | Meaning |
| --- | --- |
| `serviceEnabled.claude` / `.chatgpt` / `.opencodeGo` | Per-service on/off (default on) |
| `showCollapsedRings` | Rings beside the notch (default on) |
| `hoverToExpandEnabled` | Hover opens the panel (default on) |
| `alertsEnabled` | Limit notifications (default on) |
| `refreshIntervalSeconds` | 120 / 300 / 600 (default 120) |
| `rateLimitedUntil.<kind>` | Epoch seconds; 429 cooldown expiry |
| `notifiedThresholds` | Notification dedup keys |
| `onboardingCompleted` | First-run window shown |

## Known limits

- Claude and ChatGPT usage endpoints are undocumented. They can change shape or disappear; parsers tolerate missing fields and degrade to stale/error states rather than crashing.
- Access tokens expire (Claude's after ~8 hours) and only the owning app refreshes them. Until it runs, Claude shows last-known values marked stale with the reason named.
- The endpoint cannot tell the app whether overage billing (credits / extra usage) is enabled for every provider, so "100%" means "limit reached", not always "blocked". Claude's `extra_usage.is_enabled` is shown when present.
- Expanded panel height is estimated from row counts, not measured. It is padded generously; accounts with many scoped windows get a taller panel with some empty space at the bottom.
- Not tested across every hardware combination: external monitors (pill fallback), clamshell mode, fullscreen apps with menu dropdowns open, scaled resolutions beyond the development machine.
- Updates are manual: rebuild with `./build.sh`. The app is signed with an Apple Development (or ad-hoc) signature for personal machines; it is not notarized and not on the App Store (the sandbox would block the credential reads it depends on).
