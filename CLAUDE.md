# Miter — notes for agents

A keyboard-driven tiling window manager for macOS (Swift, SIP on),
configured in TOML. Code comments stay short; the *why*
lives here. Research write-ups, if present, are local only (`research/`, git-ignored).

## Layout

- `Sources/LayoutCore`: pure tiling engine (dwindle, master-stack,
  workspaces, minimum sizes, easing). No AppKit; unit-tested.
- `Sources/ConfigText`: TOML parser and the line-preserving editor
  (`TOMLEdit`), `HexColor`. Unit-tested.
- `Sources/miter`: the app. `WindowManager` (main thread, owns the model),
  `AppWorker` (one serial queue per app: all AX I/O), `Border`,
  `Hotkeys` (event taps), `Config`, `SettingsWindow`, `Service` (launchd).
- `probes/`: test harness and end-to-end checks (see Testing).

## macOS facts this design rests on (macOS 27, SIP on)

Verify any new private-API behaviour from a *separate* process: a dlsym'd
symbol and a 0 return don't mean the call worked.

- **Moving/resizing other apps' windows works only through Accessibility.**
  SkyLight (SLS) writes to foreign windows are silent no-ops; SLS *reads*
  work (`SLSGetWindowBounds` ~12 µs) and are used for frames and order.
- A size set is clamped to what fits at the window's current origin: grow
  size-first only if it fits, else move first. Resize ≈ 100× a move
  (10–20 ms; Music ~100 ms). Toggle `AXEnhancedUserInterface` off around
  writes (it makes apps animate their own frames).
- Titled windows can't leave the screen entirely: a ~1 px strip stays.
  Hidden workspaces park windows at a display corner; `ParkingCover` paints
  the wallpaper over the strip (from the image file, no capture).
- **Focus** = set `AXMain`, then `_SLPSSetFrontProcessWithOptions`
  (0x200 user-generated) + two `SLPSPostEventRecordTo` make-key records.
  Make-key alone doesn't switch between two windows of one app. Costs:
  AXMain ~0.8 ms, make-key ~6.9 ms; key-to-focus ~13 ms.
- **macOS only puts another app's window in front by focusing it.** So
  floating windows can't be pinned above tiles; Super+Shift+Space
  (`toggle_focus_floating`) brings them forward by focusing them. A
  keep-on-top "hop" (focus the floating window, then give the keyboard back
  without raising, using 0x0d key-change records) worked but was
  fragile and slow (~20 ms extra per focus); it was removed after commit
  fb2ef28 — see git history before reviving it.
- **Border**: our own window at level normal+1 (above all normal windows
  without ordering calls; ordering costs ~7 ms and fails for background
  apps). So windows in front of the focused one must be *cut out* of the
  ring (filled ring minus rounded rects at the windows' corner radius). Cuts are
  recomputed after focus changes, clicks and window changes (now, +50,
  +200 ms) and every 250 ms while a floating window is near the border,
  because apps can reorder windows with no event. It fades out while
  windows animate or are dragged (another process can't keep pace).
- Window corner radius: `SLSWindowIteratorGetResolvedCornerRadii` (via
  `SLSWindowQueryWindows`; returns two doubles) — 16 px for every app
  window, dialog and panel on macOS 27 (12 on earlier releases). ~25 µs,
  cached per window. The border ring's centre line is that plus half its
  width; config `radius = "auto"` (or unset) matches it.
- An accessory app (Miter) can be active with a window open: the border
  hides while Miter is active, or it would draw over Settings.
- **Dialogs**: subroles `AXDialog`/`AXSystemDialog`, AXIdentifier
  `open-panel`/`save-panel` → floating, only while on screen.
- "On screen" means layers 0, 3 and 8 (normal, floating, modal panel), not
  Miter's own windows: wxWidgets apps (Bambu Studio) show dialogs at the
  modal panel level, and counting only layer 0 skipped them as hidden.
- **Apps that hide instead of closing** (Shapr3D, Bear, Electron, Music):
  a window that should be showing but isn't on screen is treated as
  closed, whatever AX says; an AX handle that's invalid means closed.
  Showing it again comes back as a new window, with no AX event: activation
  checks the on-screen list for newcomers.
- **Launching apps** may take seconds to turn their windows into ordinary
  ones, silently (Bear): rescans at 1, 2.5 and 5 s after launch.
- **AX glitches**: AX can return junk lists for every app for a while, or
  after the permission changes. Windows still on screen but missing from
  AX are kept, with retries backing off 0.25→16 s; observers are re-created
  when AX recovers.
- **Sleep, lock, display changes**: the on-screen list empties and apps may
  not answer. Nothing is removed for being off screen while asleep/locked
  or for 3 s after a display change; everything is rescanned after.
- **Native tabs** (Ghostty, Finder, Safari…): AX and the on-screen list
  show only the selected tab's window, at the tab group's frame; a tab
  switch sends only `AXMainWindowChanged`. So a window leaving and another
  of the same app arriving at the same frame is one tile: the new window
  is swapped into the old one's place (`replaceWindow`), with no writes.
- Closing a window makes macOS activate the app's next window, possibly
  on another workspace: workspace-following is suppressed for 1 s.
- A floating window opened by a background app lands behind the focused
  app: Miter focuses it (new windows get focus).
- Focusing a window puts it in front of its own app's other windows. So
  with focus-follows-mouse, gliding across a tile onto a floating window of
  the *same* app focuses the tile, which then covers the floating window.
  Focus-follows-mouse uses the WindowServer's topmost window under the
  pointer (cached frames only decide when to look).
- Notification Center/Siri put a click-through overlay over the whole
  display while a banner shows; the software cursor is a top-layer window.
  Focus-follows-mouse ignores both.
- `SLSManagedDisplayGetCurrentSpace` tells when another Space (a native
  fullscreen app) is showing; the desktop's windows then drop out of AX.
- CGEvent timestamps are `CLOCK_UPTIME_RAW` ns. Key events reach the tap
  in ~0.1–0.3 ms.

## Performance: where the time goes (measured 2026-12-04)

- Focus (~15 ms): Miter ~1 ms; AXMain + make-key; the rest is the app
  switching its key window. Skipping make-key when the app is already in
  front changed nothing (tried, reverted).
- Workspace switch (~25 ms): Miter sends every move by +0.1–5 ms (one queue
  per app); the WindowServer shows them at +14–30 ms (the apps' side).
- New window (Ghostty): ~70 ms until the app shows it, Miter places it
  ~10 ms later, then Ghostty animates to the frame itself (~100 ms) and snaps
  to cells (~300 ms total). Not Miter's.
- Main thread is busy ~15 ms after a switch (parking covers were ~4 ms of
  it, now skipped when nothing changed; the rest wasn't pinned down, likely
  the apps' moved/activated notifications). It doesn't delay the moves.
  Moving the key tap off main wouldn't help: commands run on main.
- Floating windows' pre-park frames are written to `state.json` as soon
  as they park (`parked`), so a crash or SIGKILL doesn't strand them in
  the corner; saved places also record `floating`. Saved places hold until
  each app has answered once (up to 60 s), for apps busy at start.
- Parked windows never land where asked (macOS keeps 32 px of title bar on
  screen), so parking skips the landing re-check.
- Measure with `probes/bench.py` (workspaces 8/9) and the 'applied …
  (AX from +a to +b ms, logged +c)' log lines.

## Config

- File: `~/.config/miter/config.toml` (TOML). Workspace numbers in rules and keys are **0-based**.
- Extra keys: `animation_curve`, `[settings.border] active_colors/angle/inactive_*`,
  `[settings.layout] master_ratio`.
- Settings window and `ctl set|key|rule` edit the file with `TOMLEdit`:
  one line per change, comments and unknown keys kept, written in place
  (symlinked dotfiles stay symlinks). The file is watched (file-system events) and
  reloads on change (`hot_reload`).

## Security

- `ctl` goes over a unix socket, `~/Library/Application Support/miter/ctl.sock`
  (directory 0700, socket 0600, peer uid checked). Sandboxed apps can't
  reach it; anything that can is the user and could edit the config anyway.
  (It used to be a distributed notification: any app could send commands,
  including writing an `exec` key binding.)
- `ctl` waits for the reply (5 s timeout) and prints it; `miter doctor`
  asks the daemon (it holds the Accessibility grant). SIGPIPE is ignored
  process-wide: a client hanging up before the reply killed Miter
  (`SO_NOSIGPIPE` on the accepted socket wasn't enough).
- `ctl exec` runs only programs passed with `--allow-exec`. Test-only
  commands (`settings snapshot`, `simulate-sleep/wake`) need `--test`. The
  login item passes neither.
- Config writes: section names must be dotted bare names; keys and values
  are quoted (newlines can't escape a string). Numbers must be finite and
  < 1e9 (a `nan` would otherwise crash every start under launchd); counts
  are clamped. A read failure aborts the write; writes are atomic (temp
  file + rename on the symlink's target).
- Logs hold app names and window ids, never window titles.
- No screen capture, ever (privacy): no Screen Recording permission, no
  window images. `ctl settings snapshot` renders only Miter's own window.

## Building and running

- `scripts/bundle.sh` → `build/Miter.app`, signed with the local
  "macwm local signing" identity so the Accessibility grant survives
  rebuilds. Ad-hoc signing loses it on every build.
- Dev builds are `dev.miter.dev`; releases (`scripts/release.sh`) are
  `dev.miter`, Developer ID. macOS ties an Accessibility grant to identity +
  signature and never removes it on uninstall: when one identity had both
  signatures, the stale grant showed as on but didn't apply (fix:
  `tccutil reset Accessibility dev.miter`). The launchd label stays
  `dev.miter`: one login item, whichever build it starts.
- Login item: launchd label `dev.miter`, logs to `~/Library/Logs/miter.log`
  (`--verbose`, wall-clock times, 20 MB cap).
- `miter ctl dump` prints the state, the border's geometry self-check and
  the config in use.

## Testing

- `swift test` (LayoutCore, ConfigText); `caffeinate -di python3
  probes/regress.py` and `probes/*check.py` end to end.
- **Run under `caffeinate -di`**: a sleeping display breaks AX mid-run.
- Tests use test windows only (`probes/helper`), on workspaces 6–10,
  never the user's windows; close them by id. They run Miter with a copy
  of the user's config (`daemon.test_config`), never writing the real one,
  and put the user's login item back on exit (even on a crash).
- Input is posted through Miter (`ctl exec wmtool`, needs
  `--allow-exec`): Claude Code's own process isn't Accessibility-trusted.
  Posted keys must release their modifiers or Option/Cmd stick system-wide.
- No screenshots of the screen. Check geometry (dump's self-check, the
  window list) instead; Settings layout via `ctl settings snapshot`.
- Experiments that must not be disturbed by window management run Miter
  as `--exec-host` (manages nothing).

## Code style

- Comments: short and clear; explain *why* only when it isn't obvious, and
  put longer reasoning here. Docstrings on types and non-obvious functions.
- Commits: author `zfleeman`, end with the Co-Authored-By line.
