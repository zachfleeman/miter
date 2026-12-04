# What macOS allows a window manager (macOS 27, SIP on)

Measured on this machine (macOS 27.2.1, Apple silicon) with the probes in
`probes/`. "Independent observer" means a separate process reading the
WindowServer, never the process that made the change.

## Moving and resizing other apps' windows: Accessibility only
- **SkyLight (SLS) writes to another app's window are silently ignored**:
  `SLSMoveWindow`, transaction moves, `SLSSetWindowAlpha`, `SLSSetWindowLevel`
  return success, but an independent observer sees nothing change (checked
  during a 3 s hold, so it isn't a revert-on-exit). The calling process reads
  back its own requested value, so same-process readback can't be trusted.
  `SLSOrderWindow` fails outright. SLS writes do work on the daemon's own
  windows.
- **SLS reads work across processes:** `SLSGetWindowBounds` ~12 µs,
  `SLSGetActiveSpace` ~40 ns, `CGWindowListCopyWindowInfo` ~0.3 ms (on-screen)
  to ~0.9 ms (all).
- **Accessibility moves land.** Costs per call:

  | | set position | set size |
  |---|---|---|
  | idle test app | 46 µs | 152 µs |
  | Finder | 118 µs | 15.8 ms |
  | Brave (Chromium) | 270 µs | 14.8 ms |
  | Battle.net (CEF) | 455 µs | 20.6 ms |
  | Music | 20–80 ms | 70–114 ms |

  A resize makes the app re-lay-out, so it costs ~100× a move. First contact
  with an app (create element, list windows, match ids) costs 20–40 ms: cache
  the elements.
- **Size sets are clamped to fit the display at the window's current origin**
  (the full display frame, not the visible frame). Asked for +200 px width 8 px
  from the right edge, a window got +8. Growing toward a screen edge therefore
  has to move first, then resize.
- **Messaging timeout** (`AXUIElementSetMessagingTimeout`) is honoured exactly
  (0.25 s → 0.253 s against a frozen app). The macOS 27 default is ~1.5 s.
  A timeout means "the app didn't answer", not "no windows".
- **AX calls are answered on the app's main thread**, so an app busy resizing
  one window answers slowly about its others.

## Focus
- The private make-key call (`_SLPSSetFrontProcessWithOptions` + two
  `SLPSPostEventRecordTo`) gets an app frontmost fastest (~19 ms, tight spread)
  but doesn't reliably raise, and **doesn't switch between two windows of the
  same app** on its own. Setting `AXMain` on the target first fixes that.
- AX raise + `activate()`: ~21–28 ms to frontmost. rift's sequence (AXMain →
  make-key → AXRaise, all synchronous) blocked ~28 ms.
- An app can't activate another app unless it is frontmost itself; making an
  app frontmost over AX (`AXFrontmost`) works.

## Hiding windows (workspaces)
- Native Spaces can't be assigned with SIP on (no API; Apple DTS confirms), so
  workspaces park windows off-screen.
- macOS keeps part of a titled window on screen: Ghostty accepts x = right edge
  − 1 but y is clamped to keep 32 px of title bar, leaving a 1 × 32 px strip;
  a strict AppKit test window kept 40 × 32 px. Parking one window per app
  costs one position change; a whole workspace switches in ~20 ms.

## New windows
- The AX "window created" event arrives before the window is listed by the
  WindowServer. Brave keeps a new window invisible for ~30 ms; Ghostty shows
  it at once at its own default spot. Placing from the event takes 15–20 ms,
  so some apps show the window for 1–2 frames before it lands.
- Pressing File › New Window over AX takes ~3 ms; the same through osascript
  and System Events took ~340 ms.

## Overlays that look like they cover everything
- While a notification banner shows, Notification Center owns a layer-23
  window covering the **whole display** (Siri does the same); it's click-through.
- When macOS draws the cursor in software, a WindowServer "Cursor" window sits
  under the pointer at the top layer.

## Animation
- Each frame of a resize animation is a request the app redraws on its own
  schedule: fast apps manage ~50–60 steps per second, Music ~3 per 300 ms.
  Latest-wins delivery keeps slow apps from falling behind.
- Pacing each app to its own rate on the display link measured closer to the
  curve but looked inconsistent (neighbours moved out of step), so it was
  reverted. Animating captured window images (how Hyprland does it, as the
  compositor) was rejected: capturing other apps' windows is a privacy cost.

## Power
- The daemon holds no power assertions; idle it uses 0 % CPU with no wakeups,
  and the display sleeps normally with it running.

## Minimum sizes
- Squeezing Music's tile to ~670 px (below its 980 px minimum) did **not**
  make it drop its window from AX (tested 2026-12-02); the earlier loss had
  another cause, still unknown.
- An app with a minimum size overflows a tile narrower than that minimum
  (Music stayed 980 px wide and ran ~640 px off the screen edge).
- Reading minimums from the WindowServer, as rift does, isn't reliable here:
  `SLSPackagesGetWindowConstraints` returned zeros for every window, and the
  `SLSWindowIteratorGetConstraints` path reported a test window's *current*
  size (420×352) instead of its 900×400 minimum, zeros for another, and
  took 10 ms. So miter learns minimums: a window still >24 px bigger than
  its tile after a re-apply and 0.3 s has that as its minimum on that axis.

## Head-to-head (2026-12-02, `probes/bench.py`, release build)
Same machine and test windows; each WM alone with its own config and keys.
Time from the keypress (posted by the measuring process) until an independent
observer sees the result. miter animation off; rift's config has
`animate = false`; AeroSpace doesn't animate.

| | miter | rift | AeroSpace |
|---|---|---|---|
| Focus change, median / p90 | **18.3 / 28.7 ms** | 29.6 / 33.4 | 31.6 / 35.6 |
| Workspace switch, all windows settled | 33.6 / 36.4 ms | **32.1 / 34.2** | 57.5 / 59.8 |
| New terminal, first visible | **68 ms** (built-in) | 308 (osascript script) | 306 (osascript script) |
| Idle CPU / wakeups (20 s) | 0 % / 1 | 0 % / 0 | 0 % / 6 |
| Idle memory (top footprint) | **11 MB** (15 MB with the border on) | 18 MB | 23 MB |

Re-run 2026-12-04 (after removing keep-on-top, the settings window and the
review fixes; Miter only, workspaces 8/9, border on), two runs:

| | median / p90 |
|---|---|
| Focus change | 11.6–15.1 / 17.7–17.8 ms |
| Workspace switch, all windows settled | 26.9–29.9 / 32.1–36.1 ms |
| New terminal, first visible / settled | 64–65 / 291–296 ms |
| Idle CPU / wakeups (20 s) / memory | 0.0 % / 1 / 15 MB |

Later the same day (no presswatch blind spot; parking without re-sends;
cover updates skipped when unchanged): focus 14.6–15.1 / 17–19 ms, workspace
switch 24.6–25.1 / 27–31 ms. Where the time goes: CLAUDE.md › Performance.

A config watcher that polled twice a second showed up here as 0.2 % idle
CPU and 6 wakeups; it's event-driven now.

- (Corrected 2026-12-03.) An earlier note said ~14 ms of every number was
  macOS delivering a posted key to the event tap. Measured from the key
  event's own timestamp (uptime ns) to its arrival in Miter's tap, posted
  keys arrive in 0.1 ms median (p90 0.3). The time is in the focus work and
  the app's response. `miter ctl dump` keeps the same numbers for hardware
  keys.
- Focus key-to-focus is ~13 ms (2026-12-03). On the app's queue, making the
  target its app's main window (AXMain) costs ~0.8 ms and the make-key call
  ~6.9 ms. The no-raise route for switching within one app (key-change
  events with an 8 ms gap) measured ~35 ms, so it's only used when another
  app's floating window is on the display.
- Workspace switching is a tie with rift. It got there by running the focus
  call after the windows' moves (it blocks ~17 ms on the app's queue) and by
  reading each app's AXEnhancedUserInterface once instead of every batch.
- Memory dropped from 66 MB once the wallpaper cover kept only the strip's
  pixels instead of the whole decoded wallpaper.

## Border during animation
- The border is our window; the tile is another app's. They can't change in
  the same screen refresh. Measured during a swap (sampling both windows'
  on-screen bounds every ~5 ms):
  - border moved to each frame as it's sent: a frame **ahead** (the app shows
    a frame ~1 app frame after the AX call returns, and skips frames);
  - border replaying sent frames delayed by the app's measured latency:
    median 8–18 px off, worst 100–170 px (the skipped frames);
  - border following the window's actual bounds (SLS read each 8 ms tick; ~0.5 ms a read while windows move, not the 12 µs measured idle):
    never ahead, one refresh **behind**, median ~10 px, worst ~100–200 px in
    the fastest first 50 ms. Moving our window via SLSMoveWindow instead of
    AppKit didn't change that.
  - Replaced (2026-12-03, the user disliked the lag) by fading the border out
    (20 ms, started before the first frame) and back in at the resting frame
    (180 ms). No WindowServer reads per frame: 52 vs 65 ms CPU per swap on the
    3360 px display. A 50 ms fade-out left the old border visible for a few
    frames while easeOutQuint's first frames jump the window.
- AX broke system-wide once for ~1.5 h (2026-12-02): every app's AXWindows
  returned non-window elements and _AXUIElementGetWindow failed, with or
  without Miter running; it recovered on its own. Same symptom as the earlier
  Music "lost its window".
