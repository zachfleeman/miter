# How miter works

Swift 6 (strict concurrency), SIP on. The app is Miter (formerly macwm). Every choice below follows from `01-findings.md`: moving other
apps' windows is Accessibility-only and costs a round trip into the app, so
speed comes from never waiting on an app and never asking it more than needed.

## Layout core (`Sources/LayoutCore`)
Pure value logic with unit tests: the dwindle tree (Hyprland's default: a new
window splits the focused tile; split direction from the tile's shape, then
fixed), directional navigation over computed frames, per-display workspaces,
and the easing curve. No system calls.

## Daemon (`Sources/miter`)
- **Main thread owns the model** (`WindowManager`, `@MainActor`) and never does AX I/O.
  Handling a key is model change + frame math + enqueue: ~0.1 ms.
- **One `AppWorker` per app**, each with its own serial queue and a 0.25 s AX
  timeout, so a hung app only stalls itself. Frames go through a latest-wins
  mailbox; everything else (focus, close, lookups, placement, menu presses)
  takes an urgent lane ahead of animation frames. The drain loops until the
  queue is empty under the lock before it stops — anything else strands work.
- **Writes:** skip unchanged frames; position-only when the size is unchanged;
  grow size-first only when the new size fits at the current origin, otherwise
  move first; one EnhancedUserInterface toggle per batch; re-apply a resting
  frame once if it didn't land (4 px slack for cell-snapping terminals).
- **Discovery:** AX observers per app (created, destroyed, focus, moved,
  resized, minimised) plus NSWorkspace notifications. Standard windows are
  tiled; dialogs (AXDialog, AXSystemDialog) and file pickers (AXIdentifier
  open-panel/save-panel) are managed as floating, only while on screen. Apps
  launched while Miter runs are rescanned at 1, 2.5 and 5 s (windows that
  become ordinary without an event, e.g. Bear). On focus changes and
  activations, windows on showing workspaces that left the screen, and
  unmanaged ones that just came on screen, get their apps rescanned (apps
  that hide a window on close and show the same one again: Shapr3D, Bear).
  An app that doesn't answer keeps its windows (one retry per app, backing
  off 1–16 s); a window whose attributes time out is left as it is; a window
  whose AX handle is invalid is gone. Saved placements apply only to windows
  reported in the first 15 s after start.
- **Focus:** AXMain, then the private make-key call (SetFront + two event
  records); raise only for floating, stacked or zoomed windows. ~13 ms key to
  focus. When another app's floating window is on the display, tiles are
  focused without raising (kCPSNoWindows; tiles never overlap, so raising
  only covers floating windows), and switching within one app uses yabai's
  key-change events (0x0d resign/become key, 8 ms apart) instead of AXMain,
  which raises; that route is ~20 ms slower, so it's used only then. If the
  no-raise activation doesn't take, the window is focused normally.
- **Floating windows in front:** macOS only brings another app's window
  forward by focusing it. After a focus, click (no notification when the
  clicked window already had focus) or Cmd+Tab, the order is watched off the
  main thread (every 3 ms, ≤120 ms); a floating window behind the focused
  tile is focused for a moment (AXMain + make-key + AXRaise; the activation
  call alone doesn't raise it), and as soon as it's in front (polled 1 ms)
  the tile's app gets the keyboard back with kCPSNoWindows and no AXMain.
  ~34 ms floating-behind after a click; its app is frontmost ~20 ms. The hop
  is abandoned if focus moves on meanwhile. Same-app floating windows can't
  stay in front of the app's key window.
- **Focus follows mouse** via a listen-only tap, refused when something else is
  on top (ignoring the software cursor and screen-wide Notification Center /
  Siri overlays); floating windows are hit first (frames cached 250 ms,
  dropped on any command or AX move). Closing a window keeps the workspace:
  within 1 s of a close, an app activating a window on a hidden workspace
  doesn't switch there.
- **Input:** an active CGEventTap for keys (table lookup, swallow only bound
  keys; delivery delay from the event's timestamp is kept for `dump`), a
  listen-only tap for mouse moves, drags and button-up.
- **Border:** our own window one level above normal (no per-focus ordering).
  It fades out while its window animates or is dragged (a drag is spotted on
  the first drag event that moves the window) and fades in where it lands.
  Floating windows in front of the focused window are cut out of the outline
  (a filled ring minus their rounded frames), recut when they move.
- **Config:** `~/.config/miter/config.toml` in rift's format; unsupported
  actions are listed at startup and left unbound. app_rules: floating,
  workspace (+ focus); workspace_rules: layout.
- **App:** build/Miter.app, signed with a local identity so the Accessibility
  grant survives rebuilds; login item `dev.miter` (launchd). Waiting for the
  grant doesn't block the main thread. `ctl exec` runs only programs allowed
  with `--allow-exec`; `--exec-host` manages nothing (experiments).
- **New windows:** `new_window` presses File › New Window over AX, reserves the
  window's slot at once (that app's own windows move without animation so its
  main thread is free), and places the window straight from the AX event.
- **Workspaces:** per display; switching tiles the incoming windows first, then
  parks the outgoing ones at the bottom corner (position only, no animation).
  A 2 px window of our own showing the wallpaper covers the parked sliver.
  Activating a window on a hidden workspace shows that workspace. Quit and
  signals restore every parked window; off-screen windows found at startup are
  brought back.
- **Minimum sizes:** learned when a window stays bigger than its tile after a
  second try (24 px slack, so terminal cell snapping doesn't count). Splits and
  master-stack give each side at least its minimum (and every tile 150×100),
  taking room from neighbours; if they can't all fit, all shrink in proportion.
  Stored ratios aren't changed by minimums, so the layout springs back when the
  window leaves; resize starts from the drawn divider (and writes that), and
  moves the next divider out if minimums pin the nearest. Cleared on close and
  on retile, so expect one brief overflow per constrained window after each.
- **Dragging:** moved/resized events count only while the left button is down;
  on release, a size change moves the nearest dividers, a move swaps with the
  tile under the pointer (or moves to an empty display), else snaps back.
- **Animation:** 303 ms easeOutQuint (Omarchy), ~120 Hz timer that runs only
  while something moves; first frame sent with the key press. Apps slower than
  30 ms per resize get one resize with the stationary edge held. New windows
  and workspace switches aren't animated.

- **Spaces:** each display's desktop Space is recorded; while another Space is
  showing (a fullscreen app), windows apps leave out of their AX lists are kept
  if they still exist. A window leaving native fullscreen goes back to its
  Dwindle.Spot (split, ratio, side, sibling windows).
- **AX glitches:** managed windows an app stops listing while the WindowServer
  still shows them are kept, with rescans backing off 1–16 s; on recovery the
  app's AX observer is recreated.
- **Restarts:** trees (splits, ratios, stacks), layout modes, master ratios
  and learned minimums are saved; restored before apps report windows, and
  windows that don't come back within 4 s are pruned.

- **Displays:** a display that drops out keeps its workspaces aside and gets
  its windows back when it returns; commands without a focused window act on
  the display focus was last on.

## Testing
- `swift test` — layout core.
- `probes/*check.py`, `regress.py` — the app end to end, with test windows
  closed by id and an independent observer (WindowServer lists, AX reads,
  test windows that log the keys they receive). Test daemons run on empty
  workspaces (9; regress 8–10), never on the user's windows, clean up even
  after a crash, and hand back to the login item. Miter runs as
  build/Miter.app with its own Accessibility grant; posting input and AX
  reads go through it (`ctl exec wmtool`, `probes/daemon.py`). Posted keys
  release their modifiers (a held Option once stuck system-wide).
- `probes/focusexp.py`, `hopexp.py` + `hopsamp` — focus and floating-window
  experiments, with Miter as an `--exec-host` (managing nothing).
- `MITER_APP=<path>` runs another build of the app (bisecting regressions).
- `probes/lagtest.py` — does animation add lag (animation on vs off).
- Research probes: `slsprobe` (SkyLight), `axbench` (AX costs), `focusbench`
  (focus methods).
