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
| any **fresh** process, +0…250 ms | the **original** position, unchanged |
| the owning app's own `NSWindow.frame` | the original, unchanged |

**Conclusion: `SLSMoveWindow` (and the `SLSTransaction` move) returns 0 but is a
no-op on a foreign-owned window with SIP enabled.** The issuing connection
optimistically reflects its own requested position; WindowServer never makes it
authoritative. This also invalidates an earlier "moves a frozen (SIGSTOP'd)
app's window" result — that too was same-process optimistic readback.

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
it — see 03-architecture.
