# Nook — project guidance

Own macOS notch app (Swift/SwiftUI, no Xcode project). It replaced Notchy. Public repo (MIT).
User-facing docs: `README.md` (English only; GitHub pages, issue templates and release notes are English too). Developer docs: `docs/DEVELOPMENT.md`.
Screenshots for the README use demo sessions only (no real prompts, music, city, clipboard).
Active plan and open items: `docs/exec-plans/active/nook-notch-app.md`.

## Branches and remote

- `main` — stable, what is installed day to day. `develop` — ongoing work; merge to `main` when verified.
- Remote `olehmrvz/nook` is public. Git auth is repo-local (`credential.helper` calls
  `gh auth token --user olehmrvz`), because another `gh` account may be active for other projects.
  Never switch the global `gh` account for this repo; never name other accounts or projects in this repository.

## Build and run

- `./install.sh` — compiles `Sources/*.swift` with `swiftc` (Command Line Tools only), installs
  `/Applications/Nook.app`, signs it, restarts it. Add new system frameworks to the `swiftc` line there.
- Releases: `./release.sh` (clean tree, HEAD = origin/main) signs with Developer ID (team T2KMY2TV9W),
  notarizes, staples and publishes GitHub release `v<commit count>` with `Nook.dmg` and `Nook.zip`; installed
  copies update themselves (`Sources/Updater.swift`). The repo is public so the updater can read releases
  without a token. Release only after the user has checked the build. Never publish an ad-hoc build: the updater
  rejects builds not signed by Nook. Setup, bridge release (`--local-signing`): `docs/DEVELOPMENT.md` → Releases.
- Signing: `install.sh` prefers a Developer ID Application certificate, then "Nook Local Signing"
  (`make-cert.sh`); a stable identity keeps macOS permissions across rebuilds, ad-hoc makes macOS ask again.
  Notary credentials live in the keychain profile `nook`; only the user can create them (`!` or Terminal).
- New permission? Add its usage string to `Info.plist`, or macOS kills the app on first use.

## Checking changes

- Open tabs without the mouse: `/Applications/Nook.app/Contents/MacOS/Nook --show home|clipboard|shelf|ai|notes|mirror|calendar|timer|cuely|power|limits|close`.
  Settings window: `--show settings[:<pane>]` (`SettingsPane`); capture it with
  `screencapture -l<window id>` (it is a normal window, not the notch panel).
  `mirror` turns the camera on (first time: a macOS camera prompt) — do not open it in routine checks.
  Also `--timer <min>|stop|pomodoro|focus`, `--prompt`, `--answer allow|always|deny|terminal`.
  `--show launcher:<text>` shows search results without taking the keyboard, on the notch's display; `--show ai:<text>`
  the Agents tab on the session with `<text>` in its name; `--show translate:<text>` the drop with its translation (a real
  request through the user's subscription). A panel opened by a flag closes on
  any click outside it: when the user is busy (a game, typing), captures show it collapsed — do not retry, wait.
  `--dictate` is refused from this agent on purpose (like `--answer`); test the engine with a scratch CLI
  (docs/DEVELOPMENT.md → Dictation), the key and paste only with the user.
- Screenshots: the built-in display is 1800 pt wide, notch centred at x = 900:
  `screencapture -x -R 490,0,820,330 out.png`. "could not create image" = the display sleeps: `caffeinate -u -t 2` first.
- Settings for one run, without touching the user's: quit Nook, then
  `env -i open /Applications/Nook.app --args -headerHidden '()' -AppleLanguages '(en)' -t3Folder <folder>` (made-up
  threads: docs/DEVELOPMENT.md → T3 Code). A normal start drops them. Never plain `open`: it hands Nook this session's
  variables with its token, and Nook hands them on to every `claude -p`.
- Animations are too fast to capture: `defaults write dev.nook.app slowMotion -float 10`, restart Nook,
  capture frames, then `defaults delete dev.nook.app slowMotion`.
- Agent hooks: feed events by piping JSON into `~/Library/Application Support/Nook/agent-hook.sh <Event>`.
- Synthetic clicks do not reach the non-activating panel; use the CLI flags above instead of moving the user's mouse.

## Design rules

- Visual system lives in `Sources/Theme.swift` (palette, glass, pills, meters, ambient glow, motion helpers).
  Mockups: Figma "Sandbox", page "Nook" (variant B «Сияние» is the chosen one).
- The band under the camera (notch height) stays pure black in every mode; glow rises from below
  (`AmbientGlow(blackTop:)`). The user asked for this explicitly.
- Animations go through `Motion` (`smooth`, `quick`, `tab`) and respect Reduce Motion.
- UI text is written in Russian (the key) with an English entry; run `python3 Sources/Localization/check.py`
  (docs/DEVELOPMENT.md → Localization).

## Pitfalls

- Never touch files or run AppleScript on the main thread: a first-time macOS permission prompt blocks the
  calling thread and froze the whole notch once. Use the per-service serial queues.
- Inserted SwiftUI content appears at its final size: clip on the persistent container in `RootView`,
  not on the content, or it draws outside the growing notch.
- Never `scaleEffect` (or a `.scale` transition) a view that contains a ScrollView: AppKit shifts the scroll
  view by half the shrink and keeps that offset, so a list longer than its room opens with its first row cut.
  Use opacity, blur or offset instead.
- A vertical ScrollView is as wide as its content: one line of `.fixedSize()` texts that is too long pushes the whole
  panel past its edges. Give such a line `ViewThatFits` (as in `ReplyCard`) or let one text shrink.
- Panel header: tabs only left of the camera, one capsule right of it (docs/DEVELOPMENT.md → Header). A button beside
  the capsule slid under the notch; the user reported it as a bug.
- `~/.t3/userdata` is the user's live T3 Code: open its database read-only, never write, never read `secrets`. Print
  counts and field names only, never thread texts or titles (this repository is public).
- `range(of:options: .regularExpression)` compiles the pattern on every call: over 22 000 commands 8.4 s against 0.9 s
  with ready `NSRegularExpression` objects (`AgentHub.checkRules`).
- The agent (Claude Code auto mode) may not edit `~/.claude/settings.json`, LaunchAgents or the keychain;
  ask the user to run `Nook --install-hooks`, the menu item, or `make-cert.sh` with `!`.
- Now Playing: MediaRemote answers nothing to Nook itself (macOS 15.4+). The bridge in `Sources/MediaRemote`
  runs inside `/usr/bin/perl`; `install.sh` builds the dylib with clang and copies it into Resources.
  Test it read-only (`perl nook-media.pl <dylib>` with stdin closed after a few seconds); sending
  `toggle`/`next` would change the user's playback.
- `install.sh` signs with the Developer ID key if the keychain has one, else "Nook Local Signing"; macOS may show
  a keychain prompt for that key that only the user can answer — the build then waits.
- The tab area has a fixed height (`contentHeight`): the notch is 38 pt on this Mac, so a tab gets
  326 − 22 − 32 − 10 = 262 pt. Taller content is clipped; check new cards against that.
- The panel takes the keyboard only for text fields (`becomesKeyOnlyIfNeeded`). Do not make it key on open:
  the user's ⌘1–9 and typing would land in Nook instead of the terminal (this once switched tabs by itself).
- A fake session fed through `agent-hook.sh` from this terminal gets this agent's PID and herdr pane: its
  "Ответить" button would type into this very pane. Look at it, never press it; end fake sessions with SessionEnd.
- Test questions / plans / permissions by piping a PermissionRequest JSON into `agent-hook.sh` in the
  background, capture, then send SessionEnd for the fake session (it releases the request). `Nook --answer` from a
  process under an agent (this session included) is ignored on purpose: an agent must not approve its own requests.
- Pointer polling is event-driven: a global mouse-moved monitor starts the 30 Hz `tick`, which stops itself
  when nothing near the notch needs it. Anything new that needs hover (a new floating mode) must call
  `startTicks()` and be listed in `needsTicks`, or it will not react to the pointer.
- Keep idle cost near zero: no always-on timers faster than ~1 s, assign `@Published` values only when they
  change, pause loops with `\.motionPaused`. Endless indicators (dots, music bars) use `LayerLoop`
  (Core Animation): a `TimelineView` re-lays out the whole notch window every frame (~4 % CPU at 12 fps), and a
  SwiftUI `repeatForever` does the same at the display rate (the breathing glow cost 13–19 % while the panel stood
  open; now `AmbientGlow` animates its layer). Measure with
  `top -l 6 -s 5 -pid $(pgrep -x Nook) -stats pid,cpu,idlew,power` (idle target ≤ 0.5 % CPU).
- Only one Nook may run (two copies overwrite each other's files): unknown `--flags` exit with status 2.
- Notification islands read the Notification Center DB (needs Full Disk Access). Its format is unverified on
  macOS 27; `~/Library/Application Support/Nook/notifications-debug.log` lists bundle ids and key names only.
