# macwm

A tiling window manager for macOS aiming at Hyprland/Omarchy's navigation and
speed. Swift, SIP stays on. Research and measurements live in `research/`.

## Run
    swift build
    .build/debug/macwm

Needs Accessibility permission for the app that launches it (your terminal).
Stop any other tiling WM first (`rift service stop`).
Emergency quit: Cmd+Alt+Ctrl+Shift+Escape.

## Config
`~/.config/macwm/config.toml`, in rift's config format — a rift config can be
copied over as-is. On startup macwm prints which key actions it doesn't support
yet; those stay unbound so the keys keep working in apps. Reload with the
`reload_config` binding or `macwm ctl reload`.

Supported now: `move_focus`, `move_node`, `close_window`, `toggle_orientation`,
`toggle_window_floating`, `toggle_fullscreen_within_gaps`, `toggle_fullscreen`,
`next_window`/`prev_window`, `resize_window_by`/`_grow`/`_shrink`, `exec`,
`reload_config`; settings `focus_follows_mouse`, `animate`,
`animation_duration`, inner/outer gaps, and floating `app_rules`.

Without a config file: Omarchy's tiling keys with Cmd as Super
(`--mod alt` to use Option).

Animations follow Omarchy: 303 ms easeOutQuint. Moves run at display rate;
resizes run as fast as each app can redraw (slow apps get fewer, larger steps
and always land on the final frame).

## Control from the shell
    .build/debug/macwm ctl focus left
    .build/debug/macwm ctl dump        # print the layout in the daemon's log
    .build/debug/macwm ctl quit

## Workspaces
Every display has its own workspaces (10 by default, Omarchy-style). Switching
moves the incoming windows back into their tiles and parks the outgoing ones
just off the bottom corner of the display — position changes only, no resizes,
no animation (~20 ms for a whole workspace). macOS keeps a sliver of a parked
window's title bar on screen (a 1 px column for most apps); a 2 px cover window
showing the wallpaper (read from the wallpaper file, no screen capture) hides
it, inside the outer gap so it never overlaps a tiled window. If an app leaves
more showing, the daemon logs how much. Quitting (including Ctrl-C and the emergency key) brings every
parked window back on screen; a window found off-screen at startup is laid out
again. When an app brings forward a window on a hidden workspace (Cmd+Tab, a
notification), that workspace is shown.

rift actions supported: `switch_to_workspace`, `move_window_to_workspace`
(`follow` true/false), `next_workspace` / `prev_workspace` (`= true` skips empty
ones), `switch_to_last_workspace`; settings `default_workspace_count`,
`workspace_auto_back_and_forth`, `prevent_wrapping`.

    macwm ctl workspace 3        # show workspace 3
    macwm ctl move 2 nofollow    # send the focused window to workspace 2
    macwm ctl nextws skip | prevws | lastws

## Dragging windows
Drag a tiled window by its title bar and drop it on another tiled window to
swap them (works across displays); drop it on a display with no tiled windows
to move it there; drop it anywhere else and it snaps back. Drag a tiled
window's edge to resize: the divider moves and the neighbours follow. The
daemon never writes to a window while you're dragging it; floating windows are
left alone.

## Not yet
Window grouping/stacks, monitor focus keys, borders, floating-window navigation.
