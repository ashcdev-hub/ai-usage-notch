# AI Usage Notch

Shows how much of your Claude Code, ChatGPT, and OpenCode Go usage limits you have left, right in your Mac's notch.

![Collapsed notch with three usage rings](docs/screenshots/collapsed.png)

![Expanded panel](docs/screenshots/expanded.png)

## How it works

- Hover or click the notch to open the panel. Click again (or click outside it) to close. (On a Mac without a notch, the panel appears as a pill just below the menu bar instead.)
- Collapsed, it shows one ring per service beside the camera, with the service logo inside. Rings can be hidden in Settings.
- Only subscribe to one or two of the services? Turn the others off in Settings. Disabled services are not fetched or shown.
- Usage refreshes every two minutes. You get a notification at 80% and 100% of a limit.
- The panel never appears in screenshots or screen shares.

## Install

Needs macOS 14 or later and a Swift toolchain (Xcode).

```sh
git clone https://github.com/ashcdev-hub/ai-usage-notch.git
cd ai-usage-notch
./build.sh
```

This builds the app, signs it with your Apple Development certificate if you have one (otherwise ad-hoc signing), installs it to `/Applications`, and launches it. A short setup window opens on first launch.

## Sign-ins

The app reuses sign-ins you already have:

- **Claude Code** — your existing `claude` login.
- **ChatGPT** — your existing OpenCode or Codex (`codex login`) ChatGPT login.
- **OpenCode Go** — the workspace key from your OpenCode browser sign-in in `~/.local/share/opencode/auth.json` (reused automatically), with a paste-a-key fallback in Settings.

Settings also has sign-in and sign-out actions for each service. Nothing is uploaded anywhere except the three providers' own usage endpoints. See [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md) for where credentials live and what the app may and may not do with them.

Unofficial project. Claude and ChatGPT usage endpoints are undocumented and can change; the app shows last-known values marked "stale" if a provider stops answering.

## Docs

- [Architecture](docs/ARCHITECTURE.md) — how the panel, refresh loop, and credential handling work.
- [Development](docs/DEVELOPMENT.md) — building, testing, provider API notes, troubleshooting.

## License

MIT. Service logos belong to their owners; included here to identify each service.
