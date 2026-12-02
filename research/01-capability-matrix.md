# macOS 27.2.1 (build 26B131), arm64, SIP **enabled** — capability probe results

Machine: Darwin 27.2.0, Apple M-series. Accessibility trust for this shell: **NO**
(`AXIsProcessTrusted() == false`). All results below were obtained with no AX
permission granted and SIP fully enabled.

## ⚠️ Correction notice
An earlier draft of this file claimed cross-process SLS window moves work on
this OS. **That was wrong** — it was fooled by *same-process optimistic
readback*. The corrected, cross-process-verified findings are below.

## SkyLight private symbols present (dlsym)
All window-move / transaction / space / notification symbols resolve (presence
≠ usable effect — see below): `SLSMoveWindow`, `SLSTransaction*`,
`SLSSetWindowAlpha/Level/Transform`, `SLSOrderWindow`,
`SLSCopyManagedDisplaySpaces`, `SLSCopySpacesForWindows`,
`SLSMoveWindowsToManagedSpace`, `SLSRegisterConnectionNotifyProc`,
`SLSRequestNotificationsForWindows`, `SLSGetWindowBounds`.
Absent: `SLSWindowManagementBridge_SetRules`, `CGSSetWindowBounds`.

## The decisive test: does an SLS move of a FOREIGN window stick?

Setup: process A (`slsprobe`, a foreign connection, no AX) issues
`SLSMoveWindow` on a window owned by a separate helper process; then **fresh
processes** (new SLS connections) read the window's bounds at 0/50/100/150/250
ms. Tested on a standard **titled** AppKit window and a **borderless/floating**
window.

Result — identical for both window kinds:

| observer | reads back |
|---|---|
| the **issuing** process, immediately | the requested new position (650,350) |
| successive **fresh** processes (~30 ms apart) | the **original** position, unchanged |
| an **independent watcher** polling 500 µs for a full **3 s hold** while the mover stayed alive | never left the original position; **no** CHG recorded |
| the owning app's own `NSWindow.frame` | the original, unchanged |

The 3-second hold (mover keeps its connection open) rules out
"reverted-on-connection-close": an independent observer watching the whole time
saw the window never move at all.

**Conclusion: `SLSMoveWindow` (and the `SLSTransaction` move) returns 0 but is a
no-op on a foreign-owned window with SIP enabled.** The issuing connection
optimistically reflects its own requested position; WindowServer never makes it
authoritative. This also invalidates an earlier "moves a frozen (SIGSTOP'd)
app's window" result — that too was same-process optimistic readback.

**Control:** the watcher is not blind — when the helper moved its *own* window
via AppKit, the watcher recorded the CHG immediately. So the absence of a CHG
during an SLS move is real, not a dead sensor.

**Confound found and avoided:** rift is running and *does* grab and re-tile
standard **titled** helper windows (it resized one to 852×1067 and snapped it
back ~10 ms after each real move). So titled-window move tests are contaminated
by rift fighting back. The clean tests above therefore used **borderless**
helper windows, which rift ignores — there the only actor touching the window
was the probe, and the SLS move still did nothing.

### Render-property mutations are also no-ops on foreign windows (verified)
With an independent `CGWindowListCopyWindowInfo` observer reading during a hold,
on a borderless (rift-ignored) window:
- `SLSSetWindowAlpha(wid, 0)` → ret 0, but observed `kCGWindowAlpha` stayed
  **1.000**. No-op.
- `SLSSetWindowLevel(wid, 20)` → ret 0, but observed `kCGWindowLayer` stayed
  **3**. No-op.
- `SLSOrderWindow(wid, out)` → ret **1000** (failed).

So there is **no** fast single-call SLS path to hide, fade, or reorder another
app's window with SIP on. This matters: it kills the idea of a one-WindowServer-
call workspace hide/animation for foreign windows.

This matches the known reason yabai needs SIP partially disabled plus a
scripting addition (code running in a privileged/owning context) to move app
windows, while rift and AeroSpace move real windows via the Accessibility API.

### Latencies observed (for reference; the move latencies are of a no-op)
- Issuing-side `SLSMoveWindow`: first call ~10–11 ms (cold connection), then
  ~13–24 µs. Transaction move/commit: ~40–50 µs (async, fire-and-forget).
- These numbers describe how fast the *call* returns, not a real move.

## What genuinely DOES work cross-process with SIP on, no AX (verified)
These returned real, consistent values across independent processes:

- **Reads:** `SLSGetWindowBounds` ≈ 12 µs/call; `SLSGetActiveSpace` ≈ 40 ns
  (client-cached); `CGWindowListCopyWindowInfo` onscreen ≈ 284 µs,
  all-windows ≈ 894 µs (87 windows).
- **Space/window topology:** `SLSCopyManagedDisplaySpaces`,
  `SLSCopySpacesForWindows` return parseable data.
- **Event notifications:** symbols resolve; latency test pending (see 02).

Render-property mutations (`SLSSetWindowAlpha`, `SLSSetWindowLevel`,
`SLSSetWindowTransform`) return 0 but their authoritative cross-process visual
effect was **not** verified here; do not assume they work on foreign windows.
`SLSOrderWindow(..., relative_to=0)` returned error 1000.

## Spaces
Single Space on this machine (id=1, type=0). No alternate user Space existed, so
`SLSMoveWindowsToManagedSpace` was not exercised. Per an Apple DTS reply
(macOS 27 beta dev forums): **no supported API** to enumerate Spaces or assign
windows to them; the private Spaces plist layout changed in 27
(`Monitors`→`SpacesDisplayConfiguration`), breaking WMs that parse it, though
window enumeration and position read/write still work. Hence both rift and
AeroSpace emulate workspaces instead of using Spaces.

## Bottom line for the project
The "use fast private SLS calls to move/resize windows and beat the AX-based
managers" premise does **not** hold on this OS with SIP on. Window *motion* of
real apps is gated behind AX (or SIP-off + injection). The realistic
performance opening is **not** the move primitive itself but everything around
it — see `02-architecture-and-plan.md`.

### Caveats on these results (honesty)
- The Accessibility write path was **never exercised** here — this shell has no
  AX trust (`AXIsProcessTrusted()==false`), so AX latency numbers are not
  measured, only reasoned about from source.
- Nothing was benchmarked head-to-head against rift or AeroSpace; "rift is near
  the AX floor" is inference from reading rift's source, not a measurement.
- SLS event-notification latency was not captured (the probe's notify listener
  registered but received no deliveries — a registration detail still open; use
  rift's `src/sys/window_notify.rs` as the working reference).

## Accessibility (AX) write path — measured 2026-12-01 (AX trust granted)
Target: borderless+resizable helper window (rift ignores it), idle trivial app,
300 iterations each. Probe: `probes/axbench.c`.

- **AX moves are real.** An independent SLS watcher saw the window move to the
  AX-set position and back — unlike SLS mutations on foreign windows.
- Latency: `set_position` med 46 µs (p95 84); `set_size` med 152 µs (p95 297) —
  resize is ~3× a move because the app re-lays-out; `get_position` med 23 µs.
- Full frame: AeroSpace-style size+pos+size med 315 µs / **p95 1.7 ms**; minimal
  pos+size med 197 µs / p95 381 µs → drop the extra size set.
- **First contact is expensive:** `AXUIElementCreateApplication` + enumerate
  `kAXWindows` + match ids ≈ 25 ms. Cache AX window handles; never re-enumerate
  on the hot path.
- **Hung app (SIGSTOP):** `AXUIElementSetMessagingTimeout` is honored exactly —
  0.25 s → gave up at 0.253 s, 1.0 s → 1.001 s (err -25204 kAXErrorCannotComplete).
  **System default on macOS 27 ≈ 1.5 s** (not ~6 s as older sources say).
- Caveat: an idle helper is a best case. Real apps (Electron, busy main threads)
  will be slower; still to measure on 2–3 real apps with rift stopped.

## Real apps, rift stopped — measured 2026-12-01
Probes: `probes/axbench.c` (100 iters, 1 s timeout), `probes/focusbench.swift`
(15 round trips = 30 switches per method). Windows restored afterwards.

### Frame writes
| App | set_position med | set_size med | first contact |
|---|---|---|---|
| Finder (AppKit) | 118 µs | **15.8 ms** | 22 ms |
| Brave (Chromium) | 270 µs | **14.8 ms** (one 528 ms) | 34 ms |
| Battle.net (CEF) | 455 µs | **20.6 ms** | 42 ms |

- **Resize ≈ 100× a move** on real apps (the set blocks while the app
  re-lays-out). Moves are sub-millisecond. → Workspace switches, swaps between
  equal-size tiles, and scrolling layouts should be position-only; batch
  resizes across apps in parallel; never resize when the size is unchanged.
- ~~Chromium apps silently drop a size set that follows another too closely~~
  **Corrected 2026-12-01: this was the screen-edge size clamp, not Chromium.**
  macOS caps an AX size set so the window fits on its display *at its current
  origin* (full display frame, not the visible frame). Both "restores" set size
  while the window sat 8 px left of where it fit (28+1700 and 56+1672 both end
  at 1728 = the screen edge), so the width was clamped. Verified directly: a
  window 8 px from the right edge asked for +200 px width got +8 (to the edge);
  the same window with room got the full +200; height clamps at the display
  bottom the same way. → Order writes by fit: grow size-first only when the new
  size fits at the current origin, otherwise move first; keep a delayed
  verify-and-retry as a safety net.
- **Transient `_AXUIElementGetWindow` failures** (err -25201) hit every app for
  ~1 min after the private-API focus runs, then cleared. → Treat id-lookup
  failure as retryable, keep cached elements.

### Focus (time from command until target is frontmost / topmost)
| Method | call blocks | frontmost med (p95) | on top med (p95) |
|---|---|---|---|
| AX: AXMain + AXRaise + `activate()` (AeroSpace) | 7–12 ms | 21–28 ms (39–65) | 39–45 ms (66–72) |
| rift: AXMain → SLPS make-key → AXRaise | 28 ms | 29 ms (71) | 54 ms (74) |
| SLPS make-key alone | 17–18 ms | **19 ms (23–29)** | only 15/30 raised |
| hybrid: SLPS make-key + AXRaise on bg queue | 17–18 ms | **19–20 ms (23–24)** | 35–51 ms (63–74) |

- The **private make-key call gives the fastest and most consistent
  frontmost/key** (~19 ms, tight tail) but doesn't reliably raise.
- In a tiling layout windows don't overlap, so **raise is irrelevant for tiled
  windows** — keyboard focus is what matters. → Tiled focus: SLPS make-key only,
  issued off the input thread. Floating windows: add an async AXRaise.
- ~19 ms looks like the floor (WindowServer/app activation), not our overhead.
- rift's own sequence is the slowest measured: its AX calls run synchronously
  around the private call.

Note: an external 4K display was connected during the session; rift re-tiled
across both displays on restart.


## Resize animation — edge stability (2026-12-01)
Measured with an independent SLS watcher, focus-follows-mouse off, explicit
window ids, fresh daemon per run. Metric: how far a window's stationary edge
wanders during a 300 px resize animation (ideal 0).

| Case | Before (position-first always / size-first always) | After (order by fit) |
|---|---|---|
| Brave shrinking, right edge anchored | 30–75 px wobble | 13 px max (19 frames) |
| Brave growing toward the right screen edge | up to 75 px | 37 px max (23 frames) |
| Ghostty, left edge anchored | 0 | 0 |

A window growing toward a screen edge must move before it resizes (or the
size gets clamped), so it tears by about one animation step per frame. Apps
whose resizes cost >30 ms (Music: 70–114 ms per size set) get a single resize
with the stationary edge held, instead of a stutter. Going further needs
animating a captured image in a window we own (Screen Recording permission).

## New-window placement (2026-12-01)
The daemon reserves the new window's slot when it asks the app for it (neighbours
make room immediately) and places the window straight from the AX
"window created" event. Brave's event arrives ~60 ms after the keypress,
~20–40 ms before the window becomes visible.

- Placement takes 2–9 ms of AX — if Brave's main thread is idle. Animating the
  same app's other windows at the same time pushed it to 33–41 ms (AX calls are
  answered on the app's main thread), so that app's own windows make room in one
  instant step.
- Result over 4 runs: placed before visible in 2. In the other 2 Brave showed the
  window the instant it created it, at its own position; it was visible in the
  wrong place ~20 ms (1–2 display frames) before being moved. Nothing can move a
  window before it exists, so that is the floor.

## Does animation add lag? (2026-12-01, `probes/lagtest.py`)
Independent WindowServer watcher; times from when the daemon handles the
command. Slow app = `helper --slow-resize 90` (Music-like). Focus-follows-mouse
off, window ids explicit.

| | animation on | animation off |
|---|---|---|
| Ghostty resize: motion starts | 14.8 ms (was 13–22 before sending frame 1 with the key) | 11–17 ms |
| Ghostty: 90% of the motion done | ~122 ms | — |
| Ghostty: final frame | ~240 ms (the intended 303 ms easeOutQuint glide) | 11–17 ms |
| Slow app resize: lands | 96–200 ms | identical (single-resize path) |
| 8 presses 40 ms apart: final frame after the LAST press | 222 ms (no pile-up) | — |
| Focus a window of an app mid-animation | 51.8 ms | 50.8 ms |

Animation adds no lag beyond the deliberate glide. The ~50 ms focus is the slow
app finishing an in-flight resize (an AX call can't be interrupted); all
non-animation work (focus, close, lookups, placement, menu presses) jumps ahead
of queued animation frames. Screen-capture overlays were rejected (privacy), so
resize animation stays AX-based.

## Smoothness: display-synced, per-app-paced, display-time-aimed frames (2026-12-01)
`probes/smoothtest.py`, independent WindowServer watcher, 8 runs per case, same
test on both builds (previous build = commit 503dfc5 in a worktree).

| | before (8 ms timer) | after |
|---|---|---|
| Ghostty resize: off-curve RMS | 29.2 px | 16.7 px |
| Ghostty resize: biggest jump | 119 px | 82 px |
| Ghostty resize: gap median / p90 / max | 15.1 / 20.9 / 32.8 ms | 16.2 / 21.2 / 38.9 ms |
| Ghostty swap: off-curve RMS | 71.4 px | 45.5 px |
| Ghostty swap: biggest jump | 526 px | 393 px |
| Ghostty swap: gap p90 / max | 19.6 / 25.9 ms | 15.4 / 24.4 ms |
| Music swap (slow mover) | 92 px RMS | 91 px RMS |

Changes: CADisplayLink ticks (kept ~0.25 s past the last animation so
back-to-back actions skip its 1–23 ms startup); each window gets a frame every N
refreshes, N from its app's measured move/resize cost; each frame is computed for
the refresh at which that app will show it; size changes under 8 px are applied
once instead of interpolated (each costs a full re-layout — a 1–2 px width
difference was causing 22–37 ms stalls mid-swap). Remaining limit: frame timing
is set by each app's redraw, so resize gaps stay ~16–21 ms (p90) for fast apps.

**Reverted (2026-12-01).** In real use the user found the display-synced,
per-app-paced version *worse* — "everything is very inconsistent" — despite the
better off-curve numbers. Likely cause: windows of different apps advanced at
different paces (every 1, 2 or 4 refreshes, chosen from moving per-app cost
averages that vary run to run), so neighbours visibly moved out of step and the
same action looked different each time. Lesson: smoothness metrics per window
don't capture *consistency between windows and between runs*; judge animation
changes by eye with the user before keeping them. Back to the previous 8 ms
timer behaviour.

**Real cause of "everything is inconsistent" (2026-12-01): a queue race.** Since
the "jump ahead of animation" change, each app's queue had a "drain scheduled"
flag that was cleared only after running urgent work. Work added *while* an
urgent job ran (e.g. new-window placement arriving during a 0.25 s focus read of
Ghostty) saw the flag still set, so it sat unstarted until some later event
scheduled a drain — the slot expiring 1.5 s later. Timing-dependent, so focus,
close and new-window placement were all intermittently late. Fixed: the drain
loops until it finds nothing left under the lock, and only then clears the
flag. After the fix: 6/6 new Ghostty windows fast-placed 17–18 ms after the
created event; 10/10 rapid focus switches delivered immediately. The
display-synced pacing change was also reverted (looked inconsistent by eye).
The verify-and-retry now allows 4 px, so apps that snap to a cell grid
(Ghostty) aren't fought.

## Workspaces — parking and switch timing (2026-12-01)
- How far off-screen AX can move a window: a borderless window goes anywhere;
  titled windows are clamped so part of the title bar stays visible. My strict
  AppKit test window kept 40 px × 32 px; **Ghostty accepted x = screen edge − 1
  (a 1 px column) but y was clamped to keep 32 px**. rift parks at
  `screen.max − 1` and covers the exposed strip with its own windows.
- macwm parks at the display's bottom-right (or bottom-left if another display
  is to the right), position-only.
- Switch timing (2 Ghostty + 2 test windows, independent WindowServer watcher):
  every window moves once; the whole workspace is in place **~20–23 ms** after
  the command; hot path ~70–160 µs.
- Verified: move with/without follow, next (skipping empty), last, app
  activation of a hidden window switches workspace, empty workspace hands focus
  to Finder, focus memory per workspace, quit restores parked windows.

## Notifications vs focus-follows-mouse (2026-12-01)
Recorded with an overlay watcher during real notifications: while a banner is
showing, Notification Center owns a layer-23 window covering the **whole
display** (3360×1890, alpha 1); the banner is drawn inside it and the rest is
click-through. Siri does the same. The covered-window check now ignores
screen-wide overlays from those two owners (and anything at the cursor level).
