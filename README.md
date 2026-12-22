<div align="center">

<img src="Resources/AppIcon-1024.png" width="96" height="96" alt="Miter icon" />

# Miter

**The fastest native tiling window manager for macOS.**  
Pure Swift. SIP stays on. Requires Accessibility only (no Screen Recording).

<p>
  <a href="https://github.com/zachfleeman/miter/releases/latest"><img src="https://img.shields.io/github/v/release/zachfleeman/miter?style=flat-square&color=00cc99&label=release" alt="Latest release" /></a>
  <img src="https://img.shields.io/badge/macOS-14%2B-111318?style=flat-square" alt="macOS 14+" />
  <img src="https://img.shields.io/badge/SIP-On-33ccff?style=flat-square" alt="SIP On" />
  <img src="https://img.shields.io/badge/Swift-6-f05138?style=flat-square" alt="Swift 6" />
  <img src="https://img.shields.io/badge/Arch-Universal-111318?style=flat-square" alt="Universal binary" />
</p>

[Website](https://zachfleeman.github.io/miter/) · [Install](#install) · [Features](#features) · [Performance](#performance) · [Keybindings](#default-keybindings) · [Configuration](#configuration) · [Shell Control](#control-from-the-shell)

</div>

---

Miter is a keyboard-driven tiling window manager for macOS written in Swift. It supports dwindle BSP, master-stack, cascading stacks, a scratchpad, independent per-display workspaces, and native per-display menu bars, without disabling System Integrity Protection or asking for Screen Recording permission.

## Install

Miter is distributed as a signed, notarized universal app (`arm64` + `x86_64`) through Homebrew:

```sh
brew tap zachfleeman/miter https://github.com/zachfleeman/miter
brew trust zachfleeman/miter        # Homebrew asks once before loading a third-party tap
brew install --cask miter
```

1. **Grant Accessibility access:** *System Settings › Privacy & Security › Accessibility › Miter*.
2. **Start at login:**
   ```sh
   miter service install && miter service start
   ```
3. **Start tiling:** On first launch Miter creates `~/.config/miter/config.toml`. Press `Option + Return` to open Terminal, `Option + 1..5` to switch workspaces, or click the workspace numbers in the menu bar › **Settings…** to customize.

To upgrade later: `brew update && brew upgrade miter` (Miter restores all hidden windows before quitting and restarts its login item).  
Emergency quit at any time: `Cmd + Option + Ctrl + Shift + Escape` brings every hidden window back on screen and exits.

---

## Features

### Display-synced GPU borders
Active borders are rendered in a GPU `CAContext` layer synchronized with WindowServer via `CAFenceHandle` and tracked on an event thread. Borders follow live window drags and resizes at your display's refresh rate without fading out, and stay ordered directly above the focused window (behind floating windows, sheets, and popovers).

### Low-latency input and isolated app workers
- **Dedicated event-tap thread:** Hotkeys are intercepted on a high-priority thread (~0.3 ms median delivery). Normal typing in apps never wakes Miter's main thread.
- **Per-app serial queues:** Accessibility calls run on one serial queue per app, so a busy or hung application does not block focus, tiling, or workspace switching for other windows.
- **Fast workspace switching:** Off-main app hiding and coalesced activation keep rapid workspace switches under half a millisecond on the main thread.

### Multi-display workspaces and per-display menu bars
- **Independent workspaces per monitor (default):** Each display gets its own workspaces `1–10` (`mode = "per_display"`). Switch to `mode = "global"` in config or Settings if you prefer one shared `1–10` pool across displays.
- **Native per-display menu bars:** Each monitor's menu bar shows only that monitor's workspaces using AppKit's status-item replicants, preserving native spacing, notch clearance, light/dark vibrancy, and fullscreen hiding. Click any workspace number on either monitor to switch that monitor directly.
- **Cross-monitor movement:** Directional focus (`Opt + H/J/K/L` or `Ctrl + Opt + Arrows`) crosses into adjacent displays, including empty ones. `Ctrl + Opt + Shift` groups cross-monitor window and workspace moves, and `mouse_follows_focus = "monitors"` moves the pointer when focus changes displays.
- **Disconnect and reconnect:** Unplugging an external display merges its workspaces onto your remaining screen and surfaces its active windows if you were on an empty workspace. Reconnecting restores windows to their original display, workspace, and split layout.

### macOS-friendly defaults and presets
Default shortcuts use `Option` (`Alt`) and `Ctrl + Option`, leaving standard macOS `Cmd` shortcuts (`Cmd+Tab`, `Cmd+W`, `Cmd+1..9`, `Cmd+Arrows`, `Cmd+H`, `Cmd+-/+`) and `Option+Arrow` word navigation untouched.

On first launch, Miter opens **Settings › General** so you can verify Accessibility, enable Start at Login, turn off conflicting macOS edge tiling, and pick a shortcut scheme in one place:
- **Option (`⌥`) — Default:** Leaves `Cmd` shortcuts and `Option+Arrow` word navigation untouched.
- **Control + Option (`⌃⌥`) — Strict macOS:** Two-modifier layout for international keyboards.
- **Command (`⌘`) — Super Style:** Dedicated `Cmd` bindings, with optional one-click remapping of macOS screenshot shortcuts (`⌘⇧3–5` → `⌘⌥3–5` and `⌘⌃⇧3–4` → `⌘⌃⌥3–4`, backed up and restorable anytime).

### Native Settings window and hot-reloaded TOML
Edit `~/.config/miter/config.toml` in your editor (changes apply on save) or use **Menu Bar › Settings…** (`miter ctl settings`). Settings updates individual lines in place while preserving your comments. A watchdog restores hidden windows if Miter ever crashes or hangs, and layouts persist across restarts.

---

## Performance

Measured on an Apple Silicon MacBook Pro with dual displays using `miter ctl dump` and `top`:

| Metric | Measured |
|---|---|
| Key delivery to tap (`n = 200`) | **0.3 ms** median, **0.4 ms** p90 |
| Workspace switch hot path (main thread) | **0.1–0.5 ms** |
| Border z-order update | **~0.04 ms** median |
| Live-resize border tracking lag | **~0.17 ms** |
| Sustained resource usage | **~0.1% avg CPU**, **0 idle wakeups/s**, **~16 MB** private RAM |

Run `miter ctl dump` to inspect border geometry, z-order checks, and key delivery latency on your machine, or `miter doctor` to verify permissions and macOS settings.

---

## Default Keybindings

`Alt` is `Option`, `Ctrl` is `Control`, `Meta` is `Cmd`. All bindings live in `~/.config/miter/config.toml` (see [`Resources/default-config.toml`](Resources/default-config.toml)).

### Focus and Layout
| Shortcut | Action |
|---|---|
| `Opt + H / J / K / L` or `Ctrl + Opt + Arrows` | Focus window in direction (crosses monitors, including empty ones) |
| `Opt + Shift + H / J / K / L` | Swap window in direction (or move onto an empty adjacent monitor) |
| `Opt + .` / `Opt + ,` | Next / previous window in workspace or stack |
| `Opt + /` | Toggle split orientation (horizontal / vertical) |
| `Opt + F` | Zoom (fullscreen within gaps) |
| `Ctrl + Opt + F` | Native macOS fullscreen (returns to tile on exit) |
| `Opt + T` | Toggle floating / tiled |
| `Opt + Shift + Space` | Toggle focus between tiled and floating windows |
| `Opt + G` / `Ctrl + Opt + H J K L` | Toggle stack / join neighbor into stack (`Ctrl + Opt + G` to unjoin) |
| `Opt + -` / `Opt + =` | Shrink / grow horizontally (`Opt + Shift + -/=` vertically) |
| `Opt + S` / `Opt + Shift + S` | Toggle scratchpad / move window to scratchpad |
| `Ctrl + Opt + Space` | Cycle layout (dwindle / master-stack) |
| `Opt + Shift + Q` | Close focused window |

### Workspaces
| Shortcut | Action |
|---|---|
| `Opt + 1..0` | Switch focused display to workspace `1–10` |
| `Opt + Shift + 1..0` | Move focused window to workspace `1–10` and follow |
| `Ctrl + Opt + 1..0` | Move focused window to workspace `1–10` without following |
| `Opt + Tab` / `Opt + Shift + Tab` | Next / previous occupied workspace |
| `Opt + \` | Switch to last workspace |
| `Opt + [` / `Opt + ]` | Previous / next workspace (including empty) |

### Multi-Display (`Ctrl + Opt + Shift`)
| Shortcut | Action |
|---|---|
| `Ctrl + Opt + Shift + 1..0` | Move focused window to workspace `1–10` on the other display and follow |
| `Ctrl + Opt + Shift + Arrows` | Move focused window to display in that direction |
| `Ctrl + Opt + Shift + Tab` | Swap active workspaces between displays |
| `Ctrl + Opt + Shift + H / J / K / L` | Move current workspace to display in that direction |
| `Ctrl + Opt + Tab` | Focus next display |

### Launchers and System
| Shortcut | Action |
|---|---|
| `Opt + Return` | Open a new Terminal window (configurable to any terminal app) |
| `Opt + Shift + B` / `Opt + Shift + F` | New default browser / Finder window |
| `Ctrl + Opt + Escape` | Reload config |
| `Cmd + Opt + Ctrl + Shift + Escape` | Emergency quit (always active; restores all hidden windows) |

Mouse support: drag a tile onto another to swap, drag onto an empty display to move it there, or drag any tile edge to resize the split.

---

## Configuration

Config lives at `~/.config/miter/config.toml` and reloads automatically on save.

```toml
[settings]
animate = true
animate_resizes = true             # set false to snap resizes while keeping smooth moves
animation_duration = 0.303
focus_follows_mouse = false
mouse_follows_focus = "monitors"   # "monitors", true/"always", or false/"off"
hot_reload = true

[settings.border]
enabled = true
width = 2.0
radius = "auto"                    # matches each window's macOS corner radius
active_colors = ["#33ccffee", "#00ff99ee"]
angle = 45.0
# glow_radius = 6.0                # optional outer glow
# dim_inactive = 0.12              # optional subtle dimming over unfocused tiles

[settings.layout.gaps.outer]
top = 8
left = 8
bottom = 8
right = 8

[settings.layout.gaps.inner]
horizontal = 8
vertical = 8

[settings.ui.menu_bar]
persistent_workspaces = 5
multi_display = "group"            # "per_display" (automatic in per_display mode), "group", "underline", or "focused"

[virtual_workspaces]
mode = "per_display"               # independent 1-10 per display, or "global" for one shared pool
default_workspace_count = 10
workspace_rules = [
  { workspace = "4", layout = "master_stack" },
]
app_rules = [
  { app_id = "com.apple.Music", workspace = "3" },
  { app_id = "com.apple.Safari", workspace = 1, focus = true },
  { app_id = "com.apple.calculator", floating = true },
]
```

### Supported Key Actions
`move_focus`, `move_node`, `close_window`, `toggle_orientation`, `toggle_window_floating`, `toggle_focus_floating`, `toggle_fullscreen_within_gaps`, `toggle_fullscreen`, `next_window`, `prev_window`, `resize_window_by`, `resize_window_grow`, `resize_window_shrink`, `switch_to_workspace` (optional `display`), `move_window_to_workspace` (optional `follow`, `display`), `next_workspace`, `prev_workspace`, `next_workspace_on_display`, `prev_workspace_on_display`, `switch_to_last_workspace`, `toggle_stack`, `join_window`, `unjoin_windows`, `focus_display`, `move_window_to_display`, `move_workspace_to_display`, `swap_workspaces_with_display`, `cycle_layout`, `toggle_scratchpad`, `move_to_scratchpad`, `new_window`, `exec`, `swallow`, `reload_config`.

---

## Control from the Shell

```sh
miter ctl focus left | swap right | togglesplit | float | zoom | fullscreen | close [<wid>]
miter ctl stack | join left | unjoin | layout [dwindle|master] | scratchpad | toscratch
miter ctl workspace 3 [next] | move 2 [nofollow] [next] | nextws [skip] [display] | prevws | lastws
miter ctl display right | todisplay left | wsdisplay right | swapws [left|right|next]
miter ctl ffm on|off | mff off|monitors|always | newwindow <app> | retile | reload | settings
miter ctl key preset option|ctrl_option|command [remap|restore|keep]
miter ctl set <section> <key> <value>
miter ctl dump | miter doctor | miter ctl quit
```

> **Security:** `miter ctl exec` is disabled unless Miter is started with `--allow-exec <path>`, preventing other local processes from reusing Miter's Accessibility permission. Config `[keys]` `exec` bindings work normally.

---

<details>
<summary><strong>Building from source, testing, and releasing</strong></summary>

### Run from source
```sh
scripts/bundle.sh                                   # builds build/Miter.app
build/Miter.app/Contents/MacOS/miter service install
build/Miter.app/Contents/MacOS/miter service start
```

Or run directly without touching the login item:
```sh
open -n build/Miter.app --args --test --verbose --log ~/Library/Logs/miter.log
```
Logs rotate at ~20 MB (`~/Library/Logs/miter.log` and `miter.old.log`). If a `"macwm local signing"` certificate exists in your keychain, `scripts/bundle.sh` signs with it so your Accessibility grant survives rebuilds.

### Tests
```sh
swift test                           # LayoutCore & ConfigText unit tests
python3 probes/suite.py quick        # everyday end-to-end suite
python3 probes/suite.py full         # full release suite (includes dual-display checks when 2 monitors are attached)
python3 probes/suite.py displaycheck # run one or more probes by name
```
Probes run `build/Miter.app` on isolated test windows and empty workspaces (`6–10`), restore your running Miter when finished, and assert that your own windows were not moved.

### Release
```sh
MITER_REPO=zachfleeman/miter scripts/release.sh <version>
```
Builds a universal (`arm64` + `x86_64`) hardened-runtime app signed with a `"Developer ID Application"` certificate, notarizes via `miter-notary`, staples, verifies with `spctl`, zips `dist/Miter-<version>.zip`, and updates `Casks/miter.rb`. Then commit `Casks/miter.rb`, tag `v<version>`, push, and run `gh release create v<version> dist/Miter-<version>.zip --title "Miter <version>"`.

</details>
