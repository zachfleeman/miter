# Miter

A fast, keyboard-driven tiling window manager for macOS.
Swift; SIP stays on.

## Install

    brew tap zachfleeman/miter https://github.com/zachfleeman/miter
    brew trust zachfleeman/miter        # Homebrew asks before loading a third-party tap
    brew install --cask miter

Then grant Accessibility (System Settings › Privacy & Security › Accessibility ›
Miter) and start it at login: `miter service install && miter service start`.
On first run Miter writes its default config, `~/.config/miter/config.toml`
(keys: Cmd+1–9 workspaces, Option+H/J/K/L focus, Cmd+W close, Cmd+Return a new Ghostty window, …;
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
first. `service stop` / `uninstall` reverse it.

Emergency quit: Cmd+Alt+Ctrl+Shift+Escape. Workspaces, split shapes, stacks,
layout modes and learned minimum sizes survive restarts
(`~/Library/Application Support/miter/state.json`, same boot only).

## Config
`~/.config/miter/config.toml` (TOML). Unsupported actions are listed at startup and left unbound, so
those keys keep working in apps. Reload with `reload_config` or
`miter ctl reload`. Without a config file: built-in tiling keys with Cmd as
Super (`--mod alt` for Option).

Actions: `move_focus`, `move_node`, `close_window`, `toggle_orientation`,
`toggle_window_floating`, `toggle_focus_floating` (miter: between the tiles and the
floating windows, bringing those forward), `toggle_fullscreen_within_gaps`, `toggle_fullscreen`,
`next_window` / `prev_window`, `resize_window_by` / `_grow` / `_shrink`,
`switch_to_workspace`, `move_window_to_workspace` (`follow` true/false),
`next_workspace` / `prev_workspace` (`= true` skips empty ones),
`switch_to_last_workspace`, `toggle_stack`, `join_window`, `unjoin_windows`,
`focus_display` (a direction, `"next"`/`"prev"`, or N: 0 the main display, then left to right), `move_window_to_display`,
`move_workspace_to_display` (a direction, or `{ selector = "right", wrap_around = true }`),
`cycle_layout`, `toggle_scratchpad`, `move_to_scratchpad`,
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

Rules (`[virtual_workspaces]`):

    app_rules = [
      { app_id = "com.apple.Music", workspace = "3" },            # opens there
      { app_name = "Brave Origin", workspace = 1, focus = true }, # 0-based index; switch to it
      { app_id = "com.apple.calculator", floating = true },
    ]
    workspace_rules = [ { workspace = "4", layout = "master_stack" } ]   # or "bsp"

A workspace is an index (0-based) or a name from `workspace_names`. Rules
apply to windows as they open, not to ones already there or restored after a
restart. `display` in workspace_rules (shared workspaces only) says where a
workspace opens: `builtin`, `left`, `right`, `top`, `bottom`, a display's name or
UUID, or a list of them in order. The `stack`, `scrolling` and `floating` layouts
aren't supported.

## Behaviour
- **Animation:** 303 ms ease-out quint. Apps that resize slowly get a
  single resize instead of a stutter. New windows and workspace switches
  aren't animated.
- **Workspaces:** 10 by default, numbered once across displays
  (`virtual_workspaces.mode = "global"`, like Hyprland): each workspace is on one
  display, its key goes to it wherever it is, and a workspace nobody has yet
  opens on the display in use. A display that connects shows the lowest free
  one; new windows open on the display in use. `mode = "per_display"` gives every
  display its own 1–10 instead. On macOS 26 and later, the windows of hidden
  workspaces go into a Space of Miter's own: nothing is left on screen, a switch is
  one operation for every window, and if Miter crashes or hangs they come back by
  themselves. On earlier macOS (or with `[settings] hide_in_space = false`, read
  when Miter starts) they're parked just off the bottom corner instead, with a thin
  wallpaper-coloured strip over the sliver macOS keeps on screen; Miter also parks
  them if hiding in its Space ever stops working. Quitting brings every hidden
  window back.
- **Menu bar:** the workspaces with windows (and 1–N with
  `persistent_workspaces`), the ones showing in bold, the one in use brightest;
  with several displays, grouped by display left to right (`multi_display`).
- **Dragging:** drop a tiled window on another to swap them, on an empty
  display to move it there, anywhere else to snap back. Dragging an edge moves
  the divider.
- **Stacks**: windows share a tile as a cascade, each offset by
  `stack_offset` so every edge stays visible; the focused one is in front.
  Navigation and focus-follows-mouse treat a stack as one tile.
- **Border:** a cyan → green outline around the focused window. While
  that window animates, or is dragged with the mouse, it fades out (20 ms) and
  fades back in around where the window ends up (180 ms): a border drawn by
  another process can't keep pace with it. Floating windows in front of the
  focused window cover it (they're cut out of the outline, following the window order as it changes).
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
- **Displays:** focus, windows and whole workspaces move between them
  (`focus_display`, `move_window_to_display`, `move_workspace_to_display`, or a
  workspace key). A display that goes away leaves its workspaces, numbers kept, on
  the main display; when it comes back they return to it, except one showing on
  the other display by then.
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
    swift test                           # layout core and config editor
    python3 probes/suite.py quick        # the app end to end, everyday set (~4 min)
    python3 probes/suite.py full         # every end-to-end test (releases)
    python3 probes/suite.py closecheck   # one or more by name

The tests run build/Miter.app on test windows and empty workspaces (6–10), so
the user's windows are never moved; the suite stops the running Miter once,
puts the login item back at the end and checks the user's windows are where
they were. It keeps the display awake and stops at a locked screen. Tests that
need two displays (`globalcheck`, `displaycheck`) run only with two;
`dropcheck` (a person unplugs a display) only when named. Input is posted
through the app (`probes/daemon.py`; Claude Code's own process isn't
Accessibility-trusted). `MITER_APP=<path>` runs another build, e.g. to bisect;
`MITER_TEST_MODE=global` runs the suite with shared workspaces.

## Not yet
Unplugging a display mid-session (the return path) hasn't been tested.
