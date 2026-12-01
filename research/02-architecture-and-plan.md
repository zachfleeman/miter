# Building a faster macOS tiling WM — what's actually possible, and the plan

Target: reimplement the core navigation + speed of **Hyprland (as in Omarchy)**
on macOS 27, SIP enabled, aiming to beat rift and AeroSpace. This doc is the
honest conclusion from the on-machine probing in `01-capability-matrix.md`.

## The hard wall: moving/resizing a foreign window is AX-bound for everyone

Verified on this machine (macOS 27.2.1, SIP on, no Accessibility grant), with an
**independent** observer process watching the whole time:

- `SLSMoveWindow` and `SLSTransactionMoveWindowWithGroup` on a window owned by
  another process **return 0 but do nothing**. Only the issuing connection sees
  the new position (optimistic local echo); WindowServer never applies it, emits
  no move event, and the app's own `NSWindow.frame` is untouched. Confirmed with
  a 3-second hold so it isn't a revert-on-exit artifact.
- This is why **rift and AeroSpace both move real windows through the
  Accessibility API** (`AXUIElementSetAttributeValue(AXPosition/AXSize)`).
  Verified in rift's source: managed-window frames route
  `apply_layout → instant/animate_layout → Request::SetWindowFrames →` per-app
  thread `→ set_position/set_size` (AX). Rift's only SLS/CGS *moves* are on
  windows **it creates and owns** (drag preview, mission-control overlay, the
  corner "parking occluders"), where SLS moves do work.
- The only ways past the AX wall are Apple-blessed (none exists — Apple DTS
  confirms no Spaces/placement API in 27) or **disabling SIP + injecting** into
  a privileged context (yabai's scripting addition). Out of scope by the
  project's own SIP-on constraint.

**Consequence:** you cannot beat rift on raw move/resize throughput. The
primitive is AX for all SIP-on managers, its latency floor is set by a
cross-process AX round-trip plus the app's own redraw, and **rift already sits
near that floor** (per-app parallel writes, redundant-set skipping, position vs
position+size separation, `AXUIElementSetMessagingTimeout(1.0)`). Any honest
"faster than rift" claim must come from elsewhere.

## Where speed is actually won (and how it maps to the Hyprland/Omarchy feel)

Hyprland feels instant because of three things that, on macOS, are **not**
AX-bound and are fully under your control:

### 1. Focus navigation (the hjkl win) — the biggest felt improvement
Directional focus movement is the most-used Omarchy action. It does **not need
to move or resize any window** — it only changes which window is focused/raised.
Make focus-only changes do zero AX frame writes and zero relayout: compute the
directional neighbor in the pure layout model (nanoseconds) and issue at most a
raise/activate. This is pure-software and can be effectively instant. A WM that
accidentally triggers a relayout or AX reads on focus (AeroSpace's full-refresh
tendency) feels sluggish here; getting it right is a clear, achievable edge.

### 2. Input→action and event→reaction latency
- **Hotkeys:** bind via a `CGEventTap` (or Carbon `RegisterEventHotKey`) and act
  synchronously on a lean event loop. Keypress→layout-decision should be tens of
  µs. Never let it wait on AX.
- **Window events:** learn about new/closed/moved windows via SkyLight
  **connection notifications** (`SLSRegisterConnectionNotifyProc` +
  `SLSRequestNotificationsForWindows`, event ids 806/807/808/815/816/1325/1326)
  rather than polling. Rift uses exactly this; AeroSpace leans on per-app
  AXObservers + a full rescan of `kAXWindows`. The SLS path avoids per-app AX
  round-trips for discovery. (Note: my quick probe registered these but didn't
  capture deliveries — a registration detail to nail down during build; rift's
  `src/sys/window_notify.rs` is the working reference. I therefore make **no**
  claim about whether/when WindowServer broadcasts move events — unverified.)

### 3. A pure, synchronous, allocation-free layout engine
Computing a new tiling layout for N windows is microseconds of arithmetic. Keep
the model (BSP/dwindle + master-stack, matching Hyprland) completely separate
from I/O, synchronous, and free of cross-process calls. All the latency that
matters is in *applying* frames, so the engine should emit the **minimal** set
of frame writes and let a separate apply layer handle AX on per-app threads.

## Reads are cheap — exploit them
Verified fast with SIP on, no AX: `SLSGetWindowBounds` ~12 µs,
`SLSGetActiveSpace` ~40 ns, `CGWindowListCopyWindowInfo` ~0.28 ms (onscreen).
Use SLS reads for geometry/topology instead of AX reads wherever possible; AX
reads are the thing that stalls on a slow app.

## The apply layer: hit the AX floor exactly (match rift, beat AeroSpace)
For each relayout, per app, on that app's own thread (parallel across apps):
1. Skip any window whose target frame already matches (track a monotonic
   "last applied" frame; don't re-read via AX).
2. Toggle `AXEnhancedUserInterface` off→on **once per app per batch**, not per
   window (AeroSpace does it per window).
3. Set size **once** (AeroSpace sets it twice), set position, and only re-set
   size if the app clamped it. Separate position-only updates (moves) from
   position+size (resize) so moves skip the resize entirely.
4. Set `AXUIElementSetMessagingTimeout` to a small value (≈0.25–1.0 s) so one
   hung app blocks only its own thread, never the event loop (AeroSpace leaves
   this unset → up to ~6 s stalls).
5. Suppress the `kAXMoved/kAXResized` notifications your own writes generate, so
   you don't trigger a feedback relayout (AeroSpace doesn't filter these).

## Window decorations: the title bar can't be removed (Hyprland "borderless" doesn't port)
Hyprland can render tiled windows with no title bar because it *is* the Wayland
compositor and owns decorations. A macOS third-party WM is **not** the
compositor: it cannot remove or hide another app's title bar with SIP on. There
is no AX attribute or public API to change another app's window style mask;
yabai can do borderless-style effects only via its scripting addition (SIP off).
So "default to borderless in tiled mode" for real apps (Safari, Finder, …) is
**not achievable SIP-on**. What we *can* do: draw our own gaps/borders/overlays
(our own windows, like rift's), honor per-app float rules, and keep the title
bars. (The borderless windows in my probes were borderless only because my
helper created them that way — a WM can't impose that on foreign apps.)

## Workspaces: the honest limitation
Omarchy's instant workspace switch is, on macOS, **off-screen parking of the
outgoing workspace's windows** (native Spaces are blocked by SIP and the 27
plist change). Parking is AX position-moves, same cost as rift/aerospace. Make
it feel instant by: showing the incoming workspace **first**, parking the
outgoing **after**; never resizing on a workspace switch (position-only); and
caching parked positions from your own last write instead of AX-reading them
(an awaited AX read per hidden window is exactly what makes AeroSpace's switch
drag). Rift's "parking occluder" overlays (SLS-owned covers) are a nice trick to
hide the park visually — and those DO use fast SLS moves because rift owns them.

## Recommendation on scope and language
The performance ceiling is AX, and it is identical in any language — so this is
a preference/ergonomics call, not a speed call.
- **Swift** (AeroSpace's choice): best native ergonomics — `AXUIElement`,
  AppKit, Core Graphics, `CGEventTap` are right there, no FFI glue, easiest to
  draw our own overlay chrome. Cost: ARC retain/release overhead and less
  control over allocation, which for a WM is almost always fine. `swiftc` is
  already installed here.
- **Rust** (rift's choice): no GC/ARC pauses, lock-free hot paths, mature FFI
  (`accessibility` crate; rift's `cgs` crate is a ready SkyLight binding). Cost:
  more FFI ceremony for AppKit, and **`cargo` is not installed on this machine**
  (would need `rustup`).

Given the user wants native APIs/libraries and `swiftc` is ready while `cargo`
isn't, **Swift is the pragmatic default**; the AX ceiling makes the speed
difference negligible. Keep the layout engine a pure, value-type core with no
I/O so it stays trivially fast and testable regardless.
- **Be clear-eyed about the baseline:** rift is already a strong, SLS-aware,
  near-AX-floor Rust implementation. A new WM's realistic edge over it is (a) a
  tighter focus/navigation hot path, (b) a leaner event loop, and (c) the
  specific Omarchy UX/keybindings/animation feel — not a faster move primitive.
  The honest pitch is "rift-class speed with the Omarchy workflow," plus
  whatever micro-optimizations the benchmarks below expose.

## What to measure to actually prove "faster" (same harness, head-to-head)
Build these into the project from day one; run against rift live (don't run two
WMs at once):
1. Focus-change latency (keypress → focused window raised), the hjkl path.
2. Workspace-switch latency (keypress → all incoming windows in place).
3. New-window → tiled latency.
4. Relayout cost for N windows (split-ratio change): AX write count and
   wall-clock, with one app artificially slow (SIGSTOP a helper) to prove the
   event loop doesn't stall.
5. Idle CPU and memory of the WM daemon.

## Probe harness (reusable)
`macwm/probes/`: `slsprobe` (SLS capability/latency/matrix/watch/notify/pmove),
`helper.swift` (spawns titled or borderless test windows, scriptable), build via
`make`. These are how every claim above was tested and how to re-verify on
future OS versions.
