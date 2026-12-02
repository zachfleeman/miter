# macwm

A tiling window manager for macOS with Hyprland/Omarchy's navigation and speed.
Swift; SIP stays on. How it works: `research/02-architecture.md`. What macOS
allows and what things cost: `research/01-findings.md`.

## Run
    swift build
    .build/debug/macwm

Needs Accessibility permission for the app that launches it (your terminal).
Stop any other tiling WM first (`rift service stop`).
Emergency quit: Cmd+Alt+Ctrl+Shift+Escape.

## Config
`~/.config/macwm/config.toml`, in rift's format; a rift config can be copied
over as-is. Unsupported actions are listed at startup and left unbound, so
those keys keep working in apps. Reload with `reload_config` or
`macwm ctl reload`. Without a config file: Omarchy's tiling keys with Cmd as
Super (`--mod alt` for Option).

Actions: `move_focus`, `move_node`, `close_window`, `toggle_orientation`,
`toggle_window_floating`, `toggle_fullscreen_within_gaps`, `toggle_fullscreen`,
`next_window` / `prev_window`, `resize_window_by` / `_grow` / `_shrink`,
`switch_to_workspace`, `move_window_to_workspace` (`follow` true/false),
`next_workspace` / `prev_workspace` (`= true` skips empty ones),
`switch_to_last_workspace`, `new_window` (macwm: press File › New Window in an
app, e.g. `{ new_window = "default_browser" }`), `exec`, `swallow`,
`reload_config`.

Settings: `focus_follows_mouse`, `animate`, `animation_duration`, inner/outer
gaps, floating `app_rules`, `default_workspace_count`,
`workspace_auto_back_and_forth`, `prevent_wrapping`.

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
- **Focus follows mouse**, ignoring menus, popovers and notification overlays.

## Control from the shell
    macwm ctl focus left | swap right | togglesplit | float | close [<wid>]
    macwm ctl workspace 3 | move 2 [nofollow] | nextws [skip] | prevws | lastws
    macwm ctl newwindow <app> | retile | reload | dump | quit

## Tests
    swift test                    # layout core
    python3 probes/regress.py     # the running daemon, end to end (uses test windows)

## Not yet
Window grouping/stacks, monitor focus keys, borders, scratchpad, floating-window
navigation.
