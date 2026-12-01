# macwm

A tiling window manager for macOS aiming at Hyprland/Omarchy's navigation and
speed. Swift, SIP stays on. Research and measurements live in `research/`.

## Run
    swift build
    .build/debug/macwm                # Option is the Super key
    .build/debug/macwm --mod cmd      # or use Command / ctrl

Needs Accessibility permission for the app that launches it (your terminal).
Stop any other tiling WM first (`rift service stop`).

## Keys (Omarchy's tiling keymap, Super = Option by default)
| Keys | Action |
|---|---|
| Super + arrows | focus left/right/up/down (crosses displays) |
| Super + Shift + arrows | swap with neighbour |
| Super + J | toggle split direction |
| Super + T | toggle floating |
| Super + W | close window |
| Super + − / = | shrink / grow |
| Super + Shift + R | retile |
| Super + Shift + Esc | quit |

## Control from the shell
    .build/debug/macwm ctl focus left
    .build/debug/macwm ctl dump        # print the layout in the daemon's log
    .build/debug/macwm ctl quit

## Not yet
Workspaces, borders, snapping back user-dragged windows, floating-window
navigation, animation.
