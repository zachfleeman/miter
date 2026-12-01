# Fastest-possible architecture (SIP on, Swift)

"Fastest" = lowest keypress→final-frame latency, plus never stalling on a slow app.
Ceiling: moving/resizing foreign windows is AX-only (see 01). Everything else is
about doing the fewest AX calls, never waiting on them, and using SkyLight where
it does work.

## Settled design
1. **Single Swift daemon, synchronous hot path.** keypress → model mutation →
   frame compute (LayoutCore, µs) → diff vs last-applied → enqueue. No `await`,
   no actor hops on this path (that is where AeroSpace loses time).
2. **Input thread.** `CGEventTap` (or Carbon hotkeys; time both) → table lookup.
   Decide which modifier plays Super.
3. **One AX thread per app.** Short messaging timeout (0.25–1 s), latest-wins
   coalescing per window, skip unchanged frames, position-only writes when size
   is unchanged, one `AXEnhancedUserInterface` toggle per app per batch, filter
   our own kAXMoved/kAXResized echoes.
4. **No AX reads on the hot path.** Use `SLSGetWindowBounds` (~12 µs) to confirm
   writes and detect app-clamped sizes; cache everything else.
5. **SkyLight for everything we own:** borders, gap overlays, workspace covers,
   animation surfaces — SLS mutations work on our own windows.
6. **Event intake via SLS connection notifications** (fix probe against rift's
   `window_notify::init`), AXObservers only where SLS lacks the event.

## Decided by measurement (needs AX grant)
| Hot path | Candidates | Note |
|---|---|---|
| Focus (hjkl) | `_SLPSSetFrontProcessWithOptions` + 2× `SLPSPostEventRecordTo` (rift, `window_server.rs:make_key_window`) vs `AXRaise`+`activate()` | Focus should do zero frame writes either way |
| Workspace hide | AX off-screen parking vs `NSRunningApplication.hide()` (apps wholly on hidden workspaces) vs `SLSMoveWindowsToManagedSpace` (untested; needs a 2nd Space) | Show incoming first, hide outgoing after |
| Animation | rift-style per-frame AX writes vs **capture the window image (`SLSHWCaptureWindowList`), animate it in our own SLS window, move the real window once** | rift declares the capture call but never uses it — potential real edge. Last priority |

## Order of work
1. AX benchmark in harness: per-call set latency on helper + 2–3 real apps
   (restore frames after).
2. Fix notify listener.
3. Thinnest end-to-end daemon: enumerate, tile one workspace, hjkl focus.
   Measure keypress→final-frame with `slsprobe watch`, head-to-head vs rift.
4. Workspaces (winning hide method) → floating/fullscreen → animation.

## LayoutCore fixes (non-blocking)
- Dwindle split orientation: Hyprland splits by the leaf's aspect ratio
  (wide→side-by-side, tall→stacked); ours uses depth parity. Verify vs docs, switch.
- `Navigation.neighbor` ties are nondeterministic (dict iteration) — break by
  focus history.
