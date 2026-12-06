# Miter

A tiling window manager for macOS with Hyprland/Omarchy's navigation and speed.
Swift; SIP stays on. How it works: `research/02-architecture.md`. What macOS
allows and what things cost: `research/01-findings.md`.

## Install

    brew tap zachfleeman/miter https://github.com/zachfleeman/miter
    brew trust zachfleeman/miter        # Homebrew asks before loading a third-party tap
    brew install --cask miter

Then grant Accessibility (System Settings › Privacy & Security › Accessibility ›
Miter) and start it at login: `miter service install && miter service start`.
On first run Miter writes its default config, `~/.config/miter/config.toml`
(Omarchy-style keys: Cmd+1–9 workspaces, Option+H/J/K/L focus, Cmd+W close, Cmd+Return a new Ghostty window, …;
see `Resources/default-config.toml`). Edit it, or use the menu bar › Settings….

## Release
`scripts/release.sh <version>` builds a universal app signed with the Developer
ID (hardened runtime), notarizes and staples it, zips it into `dist/`, and writes
the cask (`Casks/miter.rb`, from `packaging/homebrew/miter.rb`; this repo is its own tap). Once per Mac:
a "Developer ID Application" certificate in the keychain, and
`xcrun notarytool store-credentials miter-notary --apple-id <you> --team-id <TEAM>`.
Set `MITER_REPO=zachfleeman/miter`. Then tag `v<version>`, push, `gh release
create v<version> dist/Miter-<version>.zip`, after committing `Casks/miter.rb`.

## Run from source
As an app (menu bar only), started at login:

    scripts/bundle.sh                          # builds build/Miter.app (icon: Resources/AppIcon.icns, drawn by scripts/make-icon.swift)
    build/Miter.app/Contents/MacOS/miter service install
    build/Miter.app/Contents/MacOS/miter service start

Or just start it: `open -n build/Miter.app --args --log ~/Library/Logs/miter.log [--verbose]`.
The login item logs window and display events, with the time of day, to
`~/Library/Logs/miter.log` (kept under ~20 MB; the previous one is `miter.old.log`).

The app needs its own Accessibility permission (System Settings → Privacy &
Security → Accessibility → Miter); it asks on first start and waits. It's
signed with the local "macwm local signing" identity when that's in the
keychain, so the permission survives rebuilds (ad hoc otherwise, and macOS
drops the permission on every rebuild). Stop any other tiling WM's login item
first (`rift service uninstall`). `service stop` / `uninstall` reverse it.

Emergency quit: Cmd+Alt+Ctrl+Shift+Escape. Workspaces, split shapes, stacks,
layout modes and learned minimum sizes survive restarts
(`~/Library/Application Support/miter/state.json`, same boot only).

## Config
`~/.config/miter/config.toml`, in rift's format; a rift config can be copied
over as-is. Unsupported actions are listed at startup and left unbound, so
those keys keep working in apps. Reload with `reload_config` or
`miter ctl reload`. Without a config file: Omarchy's tiling keys with Cmd as
Super (`--mod alt` for Option).

Actions: `move_focus`, `move_node`, `close_window`, `toggle_orientation`,
`toggle_window_floating`, `toggle_focus_floating` (miter: between the tiles and the
floating windows, bringing those forward), `toggle_fullscreen_within_gaps`, `toggle_fullscreen`,
`next_window` / `prev_window`, `resize_window_by` / `_grow` / `_shrink`,
`switch_to_workspace`, `move_window_to_workspace` (`follow` true/false),
`next_workspace` / `prev_workspace` (`= true` skips empty ones),
`switch_to_last_workspace`, `toggle_stack`, `join_window`, `unjoin_windows`,
`focus_display`, `cycle_layout`, `toggle_scratchpad`, `move_to_scratchpad`,
`new_window` (miter: press File › New Window in an app, e.g.
`{ new_window = "default_browser" }`), `exec`, `swallow`, `reload_config`.

**Settings window** (menu bar › Settings…, or `miter ctl settings`): focus,
animation, border, gaps, workspaces, start at login, and the config file's
key-binding and rule counts and anything unsupported. It edits the config
file itself, one line per change, keeping comments and everything else; and
the file is watched, so edits made in an editor apply as soon as they're
saved (`hot_reload`). `miter ctl set <section> <key> <value>` does the same
from a shell. Key bindings and rules are edited in the file.

Settings: `focus_follows_mouse` (default false), `[settings.ui.menu_bar] persistent_workspaces = N`
(miter: workspaces 1–N always in the menu bar; default 0, only those with windows; click a number to switch there, right-click for the menu),
`animate`, `animation_duration`, inner/outer
gaps, `stack_offset`, `[settings.border]` (`enabled`, `width`, `radius`),
`default_workspace_count`, `workspace_names`, `workspace_auto_back_and_forth`,
`prevent_wrapping`.

Rules, as in rift (`[virtual_workspaces]`):

    app_rules = [
      { app_id = "com.apple.Music", workspace = "3" },            # opens there
      { app_name = "Brave Origin", workspace = 1, focus = true }, # 0-based index; switch to it
      { app_id = "com.apple.calculator", floating = true },
    ]
    workspace_rules = [ { workspace = "4", layout = "master_stack" } ]   # or "bsp"

A workspace is an index (0-based) or a name from `workspace_names`. Rules
apply to windows as they open, not to ones already there or restored after a
restart. `display` in workspace_rules isn't supported (each display has its
own workspaces); nor are the `stack`, `scrolling` and `floating` layouts.

## Behaviour
- **Animation:** Omarchy's 303 ms easeOutQuint. Apps that resize slowly get a
  single resize instead of a stutter. New windows and workspace switches
  aren't animated.
- **Workspaces:** each display has its own (10 by default). Hidden windows are
  parked just off the bottom corner; a thin wallpaper-coloured strip covers the
  sliver macOS keeps on screen. Quitting brings every parked window back.
- **Dragging:** drop a tiled window on another to swap them, on an empty
  display to move it there, anywhere else to snap back. Dragging an edge moves
  the divider.
- **Stacks** (rift's): windows share a tile as a cascade, each offset by
  `stack_offset` so every edge stays visible; the focused one is in front.
  Navigation and focus-follows-mouse treat a stack as one tile.
- **Border:** Omarchy's cyan → green outline around the focused window. While
  that window animates, or is dragged with the mouse, it fades out (20 ms) and
  fades back in around where the window ends up (180 ms): a border drawn by
  another process can't keep pace with it. Floating windows in front of the
  focused window cover it, as in Hyprland (they're cut out of the outline, following the window order as it changes).
- **Master-stack layout** per workspace (`cycle_layout`): one master on the
  left, the rest stacked on the right; resize changes the master width.
- **Scratchpad:** `move_to_scratchpad` hides a window there; `toggle_scratchpad`
  shows it centred over the current workspace and hides it again.
- **Focus follows mouse** (`focus_follows_mouse = true`; off by default), ignoring menus, popovers and notification overlays;
  floating windows are reachable by mouse and by directional focus.
- **Floating windows** behave as on macOS: a focused tile can cover them, and
  `toggle_focus_floating` (Super+Shift+Space) brings them forward (macOS only
  puts another app's window in front by focusing it).
- **New floating windows come up in front, focused**, even when their app
  opens them in the background (macOS would leave them behind the focused app).
- **Dialogs and file pickers** (Open/Save panels, alerts) are managed as
  floating windows: focusable, never tiled.
- **Closing a window** keeps you on your workspace (macOS activating the app's
  next window elsewhere doesn't pull you there), including apps that "close"
  by hiding the window and reopen the same one (Bear, Shapr3D).
- **Minimum sizes:** a window that won't shrink below some size (Music) gets at
  least that, from its neighbours; every tile keeps at least 150×100.
- **Fullscreen** (native) toggles both ways; the window returns to its tile.
- **Displays:** focus and windows move between them; a display that drops out
  for a moment gets its windows back when it returns.
- **Accessibility glitches** (an app's window list going blank while its
  windows are still on screen) don't drop windows; miter retries until it's back.

## Control from the shell
    miter ctl focus left | swap right | togglesplit | float | close [<wid>]
    miter ctl stack | join left | unjoin | display right | layout [dwindle|master] | scratchpad | toscratch
    miter ctl workspace 3 | move 2 [nofollow] | nextws [skip] | prevws | lastws
    miter ctl newwindow <app> | retile | reload | dump | quit

`dump` prints the layout, the border's cut-outs with a self-check, and how
late keys reach Miter (hardware and synthetic, from the event's timestamp).

`miter ctl exec` is refused unless miter was started with `--allow-exec <path>`
for that program (otherwise any local program could run things with miter's
Accessibility permission); `exec` bindings in the config are unaffected.

## Tests
    swift test                         # layout core
    caffeinate -di python3 probes/regress.py   # the app, end to end (test windows only)

Also in `probes/`: `bordercheck`, `closecheck`, `dialogcheck`, `displaycheck`
(two displays), `dropcheck` (guided display unplug), `floatcheck`,
`fullscreencheck`, `holecheck`, `launchcheck`, `restartcheck`, `rulecheck`,
`samefocuscheck`, `floatkeycheck`, `holeoffcheck`, `newfloatcheck`, `settingscheck`, `firstruncheck`, `menubarcheck`, `inactivecheck`, `securitycheck`, `sleepcheck`, `axglitchcheck`, and `bench` (Miter only). They build and run
build/Miter.app on empty workspaces (9; regress uses 8–10), so the user's
windows are never moved, and put the login item back when done. Input is
posted through the app (`probes/daemon.py`; Claude Code's own process isn't
Accessibility-trusted). `MITER_APP=<path>` runs another build, e.g. to bisect.
Keep the display awake: `caffeinate -di`.

## Not yet
Unplugging a display mid-session (the return path) hasn't been tested.
