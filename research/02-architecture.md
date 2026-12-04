# How miter works

Swift 6 (strict concurrency), SIP on. Every choice below follows from `01-findings.md`: moving other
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
  resized, minimised) plus NSWorkspace notifications; a timed-out listing keeps
  the app's windows and retries.
- **Focus:** AXMain, then the private make-key call; raise only for floating or
  zoomed windows. Focus follows mouse via a listen-only tap, refused when
  something else is on top (ignoring the software cursor and screen-wide
  Notification Center / Siri overlays).
- **Input:** an active CGEventTap for keys (table lookup, swallow only bound
  keys), a listen-only tap for mouse moves and button-up.
- **Config:** `~/.config/miter/config.toml` in rift's format; unsupported
  actions are listed at startup and left unbound.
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

## Testing
- `swift test` — layout core.
- `probes/*.py` — the app end to end (regress, border, displays, floating,
  fullscreen, restart, AX glitch), with test windows closed by id and an
  independent observer. miter runs as build/Miter.app with its own
  Accessibility grant; event posting goes through it (`probes/daemon.py`).
- `probes/lagtest.py` — does animation add lag (animation on vs off).
- Research probes: `slsprobe` (SkyLight), `axbench` (AX costs), `focusbench`
  (focus methods).
