# Miter — notes for agents

A keyboard-driven tiling window manager for macOS (Swift, SIP on),
configured in TOML. Code comments stay short; the *why*
lives here. Research write-ups, if present, are local only (`research/`, git-ignored).

## Layout

- `Sources/LayoutCore`: pure tiling engine (dwindle, master-stack,
  workspaces, minimum sizes, easing). No AppKit; unit-tested.
- `Sources/ConfigText`: TOML parser and the line-preserving editor
  (`TOMLEdit`), `HexColor`. Unit-tested.
- `Sources/miter`: the app. `WindowManager` (main thread, owns the model),
  `AppWorker` (one serial queue per app: all AX I/O), `Border`,
  `Hotkeys` (event taps), `Config`, `SettingsWindow`, `Service` (launchd).
- `probes/`: test harness and end-to-end checks (see Testing).

## macOS facts this design rests on (macOS 27, SIP on)

Verify any new private-API behaviour from a *separate* process: a dlsym'd
symbol and a 0 return don't mean the call worked.

- **Moving/resizing other apps' windows works only through Accessibility.**
  SkyLight (SLS) writes to foreign windows are silent no-ops; SLS *reads*
  work (`SLSGetWindowBounds` ~12 µs) and are used for frames and order.
- A size set is clamped to what fits at the window's current origin: grow
  size-first only if it fits, else move first. Resize ≈ 100× a move
  (10–20 ms; Music ~100 ms). Toggle `AXEnhancedUserInterface` off around
  writes (it makes apps animate their own frames).
- Titled windows can't leave the screen entirely: a ~1 px strip stays.
  Hidden workspaces park windows at a display corner; `ParkingCover` paints
  the wallpaper over the strip (from the image file, no capture). With
  `hide_in_space` (off by default for now) they go into a Space of Miter's
  own instead (`SpaceHider`, through the "bridged operations" below):
  checked 2026-12-19 on test windows of other processes, a frame set while
  hidden lands, activating the app or the app ordering its window front or
  making it key doesn't bring it back, four windows of two apps leave within
  0.1 ms of each other 4.8 ms after the call and come back 3.3 ms after,
  order and key window unchanged; a sheet or child window goes with its
  window; the hidden window stays in the WindowServer's all-windows list
  (not the on-screen one) and in AX; when Miter dies they come back by
  themselves. Each hide is checked 150 ms later and a window still on
  screen is parked instead; a window coming back isn't taken for closed for
  800 ms (`spaceShownAt`); quitting shows everything and leaves the Space to
  go with the process (destroying one with a window still in it is untested).
  Shows are sent before hides: sampled every 1 ms from another process over
  20 switches (research/08-exec `_switchwatch.py`), the outgoing windows left
  in the same sample the incoming ones came, 4–14 ms after the key, never a
  moment with neither. A window whose tile changed while hidden comes back
  once the WindowServer has its new frame (read every 2 ms off main, at most
  80 ms: the app's AX reply comes first, and shown then a grown window came
  back at its old size for 13 ms): at its tile, where it rested before, or
  still for 12 ms after leaving where it was (an app that rounds or holds a
  minimum; "where it was" is its last frame from Miter, else where Miter
  found it, `foundAt`), 20 ms if it never moved. A display's incoming
  windows, ready or not, wait for the last of them (`revealReady`) and the
  switch keeps its outgoing windows (`heldHides`): all in one flush.
  Whatever waits is shown after 120 ms anyway (a frozen app), on any path,
  not only a switch; a reveal re-checks that its workspace still shows;
  the border stays where it is until the window shows. Measured
  (research/08-exec `_switchwatch4.py`, from another process, 1 ms; two
  windows outgoing, two apps incoming): every incoming window shows in one
  sample with the outgoing ones leaving in it, at its settled frame,
  19-36 ms after the key (a plain window, one rounding to 23 px, one held at
  its 1300 px minimum), 124-126 ms with a frozen app (at its old frame,
  resized when it thawed); the first switch after a restart 11-26 ms; the
  ring moves after its window shows (4-14 ms later); two switches 15 ms
  apart leave nothing hidden on screen. After a restart a rounding window's
  ring stayed around its tile (7-14 px off) until 478 ms, likely the 450 ms
  landing check (its size didn't change, which proves nothing; `restedAs`
  isn't kept across restarts): not looked into. Windows come back to the
  display's home desktop, not whichever macOS desktop is showing. If no
  window of a batch goes, hiding is off for the rest of the run: windows
  still hidden are parked first (the write lands while hidden) and come
  out of our Space at the corner 0.2 s later, never in view. Test-only
  faults force both fallbacks (`ctl simulate-fault space-hide|ax-batch
  on|off`, `--test`).
  A hang: a watchdog thread ends Miter when main hasn't answered for 10 s
  while windows are hidden (launchd relaunches it; the windows come back as
  it dies). Not tested: two displays, real apps, a lock or fullscreen Space
  during a crash, a second macOS desktop.
  Tested by `probes/spacecheck.py` and the suite with `MITER_TEST_SPACES=1`.
- **Focus** = set `AXMain`, then `_SLPSSetFrontProcessWithOptions`
  (0x200 user-generated) + two `SLPSPostEventRecordTo` make-key records
  (their point is −1,000,000 in four doubles at 0x10-0x2F, as yabai writes
  it since #2816: the 0xFF/NaN fill before can be sanitized, ended file
  drags and dropped Chromium app shims, per alt-tab and Loop).
  Make-key alone doesn't switch between two windows of one app. Costs:
  AXMain ~0.8 ms, make-key ~6.9 ms; end to end, see Performance.
- **macOS only puts another app's window in front by focusing it.** So
  floating windows can't be pinned above tiles; Super+Shift+Space
  (`toggle_focus_floating`) brings them forward by focusing them. A
  keep-on-top "hop" (focus the floating window, then give the keyboard back
  without raising, using 0x0d key-change records) worked but was
  fragile and slow (~20 ms extra per focus); it was removed after commit
  fb2ef28 — see git history before reviving it.
- **Border**: our own window, put directly above the focused window in the
  window order, at that window's level (0, or 3/8 for panels and modal
  dialogs): whatever is in front of the window is then in front of its
  ring, floating windows and overlapping tiles included, with nothing to
  cut out. A window that's focused or raised jumps over its border, and an
  order made before that is undone, so the border is ordered only once the
  window order (read on `listQueue` at once and 25, 60 and 200 ms after
  focus changes, clicks and window changes, and every 250 ms while a
  floating window or an overlapping tile is near) shows it isn't directly
  above. In between (about 20 ms after a focus change) the ring is where
  it was in the order: only visible where another window crosses it.
  Only AppKit's `order(.above, relativeTo:)` does this, on the main thread
  (0.3 ms median, p90 1.1, 11 ms at worst over 459 calls); `SLSOrderWindow`
  on an AppKit window returns 0 and changes nothing. Ordering makes AppKit
  keep the window below the menu bar (`RingWindow` refuses). Inactive
  borders are ordered the same way, each above its own window.
  A window's sheets and child windows stay directly above it, so its border
  ends up above them too: unmanaged windows of the same app still in
  between after an order are accepted (it used to re-order on every check;
  seen on Shapr3D, which at times keeps a panel of its own over its window).
  A sheet coming up raises its window over the border and sends only a
  focused-window notification: that rechecks the order as well.
  `--border-cutouts` is the way before (level normal+1, windows in front
  cut out of the ring); no test covers it any more, and the login item
  doesn't pass it. **Moves are followed in the same frame**
  (`BorderFollower`): WindowServer "moved" events (806) for the focused
  window arrive on a second connection read on a thread of its own
  (`SLSNewConnection`, its event port as a run-loop source,
  `SLSRegisterConnectionNotifyProc`, `SLSRequestNotificationsForWindows`
  with that one window), 5-11 ms after the app's change whatever main is
  doing, and the border window (ours) is moved there with a SkyLight
  transaction (`SLSTransactionMoveWindowWithGroup` + commit), which lands
  with the window: 0.2 ms behind it (median) as another process reads both,
  for a window moving itself and one dragged, border on throughout
  (`probes/followcheck.py`; without it: one catch-up in 40 steps, ~32 ms
  late, and faded out for the drag). AppKit's setFrame from the same
  callback was a frame late in a third to half of the steps (Fable's
  probes, research/06-fable). AppKit's idea of the frame goes stale after a
  raw move: the next placement sets it whatever it says. A size change isn't
  followed (a scaled ring distorts and handing it back to AppKit at rest
  wasn't solved): the border fades out while windows animate or are resized,
  and for a drag that turns into a resize. `--border-no-follow` turns it off.
  It goes around the window's real frame, which isn't always its tile
  (next section); a floating window that moves by itself is followed (its
  frame is read on `listQueue` 30 and 150 ms after the last move
  notification: other processes see it late; the border is ~30 ms behind).
- Window corner radius: `SLSWindowIteratorGetResolvedCornerRadii` (via
  `SLSWindowQueryWindows`; returns two doubles) — 16 px for every app
  window, dialog and panel on macOS 27 (12 on earlier releases). ~25 µs,
  cached per window. The border ring's centre line is that plus half its
  width; config `radius = "auto"` (or unset) matches it.
- An accessory app (Miter) can be active with a window open: the border
  hides while Miter is active, or it would draw over Settings.
- **Dialogs**: subroles `AXDialog`/`AXSystemDialog`, AXIdentifier
  `open-panel`/`save-panel` → floating, only while on screen.
- "On screen" means layers 0, 3 and 8 (normal, floating, modal panel), not
  Miter's own windows: wxWidgets apps (Bambu Studio) show dialogs at the
  modal panel level, and counting only layer 0 skipped them as hidden.
- **Apps that hide instead of closing** (Shapr3D, Bear, Electron, Music):
  a window that should be showing but isn't on screen is treated as
  closed, whatever AX says; an AX handle that's invalid means closed.
  Showing it again comes back as a new window, with no AX event: activation
  checks the on-screen list for newcomers.
- **Launching apps** may take seconds to turn their windows into ordinary
  ones, silently (Bear): rescans at 1, 2.5 and 5 s after launch.
- **AX glitches**: AX can return junk lists for every app for a while, or
  after the permission changes. Windows still on screen but missing from
  AX are kept, with retries backing off 0.25→16 s; observers are re-created
  when AX recovers.
- **Sleep, lock, display changes**: the on-screen list empties and apps may
  not answer. Nothing is removed for being off screen while asleep/locked
  or for 3 s after a display change; everything is rescanned after. Nor for
  missing from AX while asleep/locked: on 2026-12-18 the displays woke for a
  second at the lock screen, an app's launch made Miter rescan, and AX and
  the WindowServer's list (`existingWindowIDs`) were both empty: every
  window was dropped, and came back after unlocking as new, on the visible
  workspace.
- **Starting where the desktop can't be seen** (a restart, a crash or an
  update at the lock screen, with the display asleep, or while a fullscreen
  app's Space is showing): apps list no windows then, and that isn't the
  windows being gone. Until the screen can first be trusted (`trustedAt`)
  the saved layout is held: the start-up grace periods (15 s, 60 s) count
  from then, a scan that lists nothing doesn't count as the app's answer,
  restored tiles aren't pruned, and `state.json` isn't written (a second
  start during the same lock reads it again). A command that arrives while
  Miter takes the screen for locked, and it isn't, ends the wait (a missed
  notification). At a real lock (2026-12-18, in the log) AX listed nothing
  and the WindowServer still listed the windows; Miter had no idea it was
  locked, and 34 s after starting it dropped the layout. It used to count
  everything from launch. A process started at the real lock screen reads
  `CGSSessionScreenIsLocked` 1 and the display asleep (checked the same
  day, from a fresh process). With several displays the hold is only while
  none shows a desktop; after that, restored tiles of a display that shows
  a fullscreen app's Space wait until its desktop is back. Run on two
  displays (2026-12-18), that wait outlasted the 60 s grace for saved
  places, and the windows that came back after it were taken for new ones
  reusing old ids: their saved tiles were dropped and they were tiled on
  the workspace showing (the user's three, on test workspace 9). A saved
  tile now goes to another window only when the saved owner's pid differs.
- Lock signals: besides `CGSSessionScreenIsLocked` and the notifications,
  loginwindow keeps darwin notify states any process can read at any time
  (`com.apple.sessionagent.shieldWindowIsShowing`, `…screenIsLocked`; per its
  log set 64 and 129 ms after a lock, while `CGSSessionScreenIsLocked` can
  stay unset through the password delay). Seen on two real locks
  (2026-12-19, polled every 100 ms from another process): the shield and
  `CGSSessionScreenIsLocked` were set in the same poll, `screenIsLocked` up
  to a second later; with the display awake again but still locked all
  three stayed set; at unlock all three cleared in the same poll. So the
  keys give no earlier signal than `CGSSessionScreenIsLocked` (both of those
  locks came with the display sleeping; the password-delay case is unseen):
  not used, only logged on every `screen:` line.
- A window in native fullscreen has its tile saved too (`fullscreen` in
  `state.json`): after a restart it comes back to it, not as a new window.
- **Native tabs** (Ghostty, Finder, Safari…): AX and the on-screen list
  show only the selected tab's window, at the tab group's frame; a tab
  switch sends only `AXMainWindowChanged`. So a window leaving and another
  of the same app arriving at the same frame is one tile: the new window
  is swapped into the old one's place (`replaceWindow`), with no writes.
- Closing a window makes macOS activate the app's next window, possibly
  on another workspace: workspace-following is suppressed for 1 s, and
  Miter focuses a window on its own workspace instead. Never the one it
  just asked to close (`closing`): Shapr3D only hides it, focus goes to
  the app in use before, and focusing the hidden window again showed it
  again ("won't close").
- **A close command takes the border away at once.** Apps can be slow to
  close a window (Bambu Studio keeps it on screen ~0.57 s after its close
  button is pressed, and doesn't answer AX meanwhile), and the border
  stayed until the window went. If the window is still there a second
  later (a "save changes?" question), the border is back. Closes made in
  the app itself aren't known until the window goes.
- A floating window opened by a background app lands behind the focused
  app: Miter focuses it (new windows get focus).
- Focusing a window puts it in front of its own app's other windows. So
  with focus-follows-mouse, gliding across a tile onto a floating window of
  the *same* app focuses the tile, which then covers the floating window.
  Focus-follows-mouse uses the WindowServer's topmost window under the
  pointer (cached frames only decide when to look).
- Notification Center/Siri put a click-through overlay over the whole
  display while a banner shows; the software cursor is a top-layer window.
  Focus-follows-mouse ignores both.
- `SLSManagedDisplayGetCurrentSpace` tells when another Space (a native
  fullscreen app) is showing; the desktop's windows then drop out of AX.
  `SLSSpaceGetType` is 0 for a desktop and 4 for a fullscreen app's Space
  (read by `wmtool space`): the Space showing at start is taken for the
  desktop only if it is one, else the first desktop a display shows later.
  It used to be whichever was showing, so after a start under a fullscreen
  app the desktop counted as "another Space".
- **WindowServer window events reach a normal AppKit app** (not used
  yet; measured 2026-12-18 with test windows, SIP on):
  `SLSRegisterNotifyProc(proc, event, ctx)` after
  `SLSRequestNotificationsForWindows(cid, wids, n)` (asked again for new
  windows) delivers 806 moved, 807 resized, 808 reordered (a level change
  too), 815 ordered in, 816 ordered out, 804 closed, 811 window created,
  1508 front app changed, with the window id first in the data. Names for
  157 event numbers come from SkyLight's `WSLogStringForNotifyType`
  (research/06-fable/notify_named.txt). They come only while `NSApp.run()` runs the event
  loop: pumping the run loop, or draining `SLSGetEventPort` by hand, gets
  nothing (why an earlier probe saw none). A move, a raise with no
  activation and a show arrive 10-18 ms after the app made them; 816
  comes ~270 ms after a hide or close, later than AX (45-50 ms). So they
  could replace the order polling and the floating-window frame reads,
  not close detection.
- CGEvent timestamps are `CLOCK_UPTIME_RAW` ns. Key events reach the tap
  in ~0.1–0.3 ms. A fresh process's *first* posted key reached its command
  ~11 ms late (0.3–0.5 ms after a no-op event first): `wmtool` warms up
  before timing a key press.
- **A WindowServer round trip waits for the frame being drawn.** Any
  synchronous call (`CGWindowListCopyWindowInfo`, `SLSGetWindowBounds`, a
  window's `setFrame`) can stall 2–7 ms while the screen updates, and
  10–26 ms during a workspace switch or an app activation. The SLS list
  calls (`SLSCopyWindowsWithOptionsAndTags`) are 2–5× cheaper at the median
  and stall just the same. So window lists are read on `listQueue`, never on
  the main thread in a hot path. The border's place in the order is checked
  against a read that arrives later (see Border), never one made on main.
- Two more calls that block: `NSWorkspace.frontmostApplication` takes ~10 ms
  just after a focus change (asked on the app's queue instead, with
  `_SLPSGetFrontProcess`), and `_AXUIElementGetWindow` is a round trip to
  the app, up to 14 ms while it's busy (ids are cached per element, and
  moved/resized notifications skip it unless a drag or a floating window
  can be involved: every animation step sends one).
- Main-queue blocks run behind events that are already waiting. A focus
  change's AX notification arrives ~0.7 ms after the command, so a border
  update left to `DispatchQueue.main.async` waited behind its handler:
  commands apply the border before they return (`applyBorder`).
- A window's new frame shows in *another* process's `SLSGetWindowBounds`
  about a frame after its owner set it (the owner reads it back at once),
  and later while an app activation is in flight. That outside view is the
  nearest thing to "on screen" that can be measured without capture.

## Windows that won't take their tile's size

Apps refuse sizes: a minimum (in the log: Music 980 px wide, Shapr3D and
Bambu Studio 1000, Preview 708), a maximum, or sizes rounded to steps
(terminal cells). A window's AX attributes don't say (`wmtool axattrs`
lists them); the way to know is to ask for a size and read what came back.
Everything below is checked on test windows (`probes/mincheck.py`); learning
a minimum, the held resize, the per-app memory and the border were also run
once on Music, Shapr3D, Bambu Studio and Preview (2026-12-18), which found
the next two points.

- **An animation's last steps round to its target**, so the final request
  writes nothing: it is still read back as a resting frame (`unverified`).
  Before, a minimum first met at the end of an animated resize was never
  learned (Music stayed 384 px off screen until the next layout).
- **A tile that left its place by itself** (Shapr3D restored its own frame
  seconds into launching, on top of its neighbour) is written again when a
  rescan of its app reads a frame that isn't where it rests: not during a
  drag, at most once a second per window, and only once its frame has been
  the same for a second (a rescan can run ahead of a write).
- **Where a tile really is**: each resting frame is read back on the app's
  queue 25 ms after it was sent and, if it isn't the frame asked for, again
  30 ms later (`settle`). Not where asked, unchanged between the two reads,
  *and* a size other than the one before the request: the app took the
  request at once and holds the window there. Main is told (`onLanded`) and
  keeps the frame in `actualFrames`; the border and the overlap test use
  it, and nothing on main reads the WindowServer for it.
  A size still as before proves nothing (already at its limit, or an app
  that hasn't started resizing), and one still changing is an app animating
  itself: both wait for the old check (re-sent at 150 ms, read at 450 ms).
- Asked again for a size it rested off before, a tile is expected to rest
  the same way (`restedAs`), so after a workspace switch the border is
  painted once, in the right place, before the worker has answered.
- **Published limits**: the minimum an app gives the WindowServer (NSWindow
  minSize, content limits, Auto Layout's) is read with
  `SLSWindowIteratorGetConstraints` (min, max, current) on the app's queue
  (~0.24 ms) and laid out around from the start, then checked like any
  supposed minimum. An app that sets it as it shows the window gets it to
  the WindowServer ~250 ms later (the test helper does), after Miter has
  learned it by trial; so it's read on a window's first six scans, and one
  that arrives late still counts. What's published is the smaller of the
  app's minimum and the window's size then (a window made smaller than its
  minimum gives its own size: checked 2026-12-19 from another process), so
  it's a lower bound, the whole minimum for windows made at least that big
  (Music publishes 980×600, its learned minimum). Resize increments aren't
  published, nor limits an app enforces only while resizing. System
  Settings publishes a maximum of 740×inf.
- **Minimums**: held there and bigger than asked is a minimum: learned
  50–70 ms after the window appears (it took 450 ms+, overlapping its
  neighbour meanwhile). Each learned minimum is asked once more 1 s later.
- **Asking for less** (`askForLess`): set a size below the supposed
  minimum, at the window's place, and read it back, at once and, if
  nothing changed, 250 ms later (an app that resizes late). A window that
  keeps its frame has the minimum, and nothing shows; one that shrank has
  no such minimum, and the layout runs again. Used for the 1 s re-check,
  for a minimum taken from the app's other windows, and when a resize is
  held by minimums (the resize is repeated if one turns out gone). At most
  once a second per window: resize keys repeat, and each question is a
  resize request (Music takes ~100 ms). Minimums used to only grow until
  `retile`.
- **A few pixels over** (up to 24) may be an app rounding up to whole
  steps: it is asked for 48 px less; if it shrinks, the app rounds
  (remembered per app) and slight overshoots are never minimums for it.
  Before, anything up to 24 px over was ignored, minimum or not.
- **Per app**: the last minimum learned for a bundle id (`appMinSizes` in
  `state.json`, kept across boots, unlike the rest) starts that app's next
  window, unchecked: it is asked for less the first time the minimum
  shapes the layout. Apps without a bundle id get none.
- **Minimums that don't fit** (`place` in LayoutCore): each tile keeps the
  larger of its share and its minimum, spread from one edge to the other
  and overlapping, all on screen. They used to shrink in proportion: every
  window then overflowed its tile, the last one off screen. Directional
  focus goes by the tiles' centres, so overlapping tiles stay reachable;
  tiles exactly on top of each other go by id.
- When tiles overlap as they rest (that, or a window that won't shrink),
  focus raises the window (AXRaise) and the border's 250 ms recheck runs
  for them as for floating windows; otherwise neither is done. A gap
  narrower than the border counts as overlapping for the recheck.
- A resize that minimums hold does nothing on screen (there is nowhere for
  the divider to go); the reply and the log say `held` instead of
  `no divider`.
- A window that won't grow to its tile leaves the rest of the tile empty;
  the border is around the window.
- Not followed: a window that changes its own frame later with no rescan
  of its app (rescans come with its window, focus and launch events): its
  border stays where it last rested until then. An app more than ~400 ms
  late with a resize can still be taken to have a minimum, as before.
- A held mouse button while a layout moves windows isn't a drag: a tile
  being animated or placed in the last half second, or one whose window
  the pointer isn't on, is moving because Miter moved it. It used to be
  taken for one (a button held on a third window while two swapped: both
  "dragged", the third squeezed to 127 px on release). A real drag begun
  in that half second is taken up at its first move after it. One that
  also ends inside it isn't a drag: the app is rescanned 1.1 s after the
  release, which writes the tile back. The pointer test reads the window's
  frame from the WindowServer on main: once per move with a button down,
  until the drag is taken up.
- `ctl dump` has a `border check` line, all read from the WindowServer:
  how far the border is from the focused window's real frame, how many
  ring samples lie over windows in front of it or under windows behind it
  (all 0), where the ring is in the window order (`directly above its
  window`, or `above its window and the N attached to it`), and what the
  order calls cost. The follower's connection also takes the focused
  window's 808 (reordered, ~15 ms after a raise): its place is re-checked
  at once, not at the next of the 25/60/200 ms reads (still there).
- `miter doctor` warns while macOS's own edge-drag tiling is on
  (`com.apple.WindowManager` EnableTilingByEdgeDrag/Top/OptionAccelerator;
  a key that isn't there means on): it moves windows Miter tiles.

## Displays: workspaces shared across them

`virtual_workspaces.mode = "global"` (the default; Rift's name): workspaces are
numbered once, as in Hyprland/Omarchy. Before (still `"per_display"`) every
display had its own 1–10, so a second display sat on its own empty "1" and every
workspace key acted on the display in use: nothing reached the external one.

- The model didn't change shape: each display keeps its `WorkspaceSet`, and in
  global mode a workspace number has windows on one display only.
  `WorkspaceMap` (LayoutCore, unit-tested) decides where things go; moving a
  workspace is `exchange` of its tree, focus memory and layout between two
  sets, and `state.json` keeps its format (0.1.6 reads what this writes).
- Invariants, shown in `ctl dump` (`workspaces:` line) when broken: every
  display shows one workspace, no workspace is on two. They're restored after
  any change (`fixWorkspaces`): at start (a per-display `state.json` with two
  "1"s: the second display's are renumbered to free numbers, and saved places of
  windows still to come follow, `startMoves`), on reload, on display changes,
  and when a window arrives with an old place.
- A workspace key goes to the display that has it (focus moves there); a free
  one opens on the display in use, or the one `workspace_rules` pins it to
  (`display`: builtin/left/right/top/bottom/name/UUID). With fewer workspaces
  than displays the mode falls back to per display.
- Focusing an empty display moves the pointer there and activates Finder; a
  hidden window taking focus then (Finder's) is ignored, so commands and new
  windows stay on that display. New tiled windows (after the first 2 s) open on
  the display in use, wherever their app put them: apps open windows on the
  display of their key window, which is never the empty one.
- `settle` moves windows after any change between displays: newly hidden ones
  park at their new display's corner, floating ones keep their place relative
  to the display (`carry`, also applied to a parked one's way back).
- A display that leaves puts its workspaces on the main one, numbers kept; when
  it returns they go back, except one the main display is showing by then, or a
  window moved meanwhile. `ctl simulate-display-off/on <id>` (needs `--test`)
  runs that path without unplugging anything.

## Performance: where the time goes (measured 2026-12-17, from the command's start)

- Focus within one app: the app has the key window at +1 ms. Another app:
  +16–20 ms, all of it the activation (the same with the border off).
  Skipping make-key when the app is already in front changed nothing
  (tried, reverted). The border is in the WindowServer at +11 ms (same app)
  or +23 ms (other app, behind the activation).
- Workspace switch: Miter sends every move by +0.1–5 ms (one queue per app);
  the WindowServer has them at +16–23 ms (the apps' side), the border with
  them.
- `probes/bench.py` gave focus ~15 ms and switch ~25 ms (2026-12-04), from
  the key press and before `wmtool` warmed up its event posting; it hasn't
  been rerun since.
- New window (Ghostty): ~70 ms until the app shows it, Miter places it
  ~10 ms later, then Ghostty animates to the frame itself (~100 ms) and snaps
  to cells (~300 ms total). Not Miter's.
- Main thread after a command, before and after the blocking calls above
  came off it (2026-12-17): a key pressed 8 ms after a switch waited
  10–11 ms (p90 14) and now ~3 ms (p90 5–7); bound-key delivery to the tap,
  p90, 8–20 ms → 0.2–0.5 ms; the 'applied … logged' line after a switch
  +32 → +12 ms. Timed spans on main (an instrumented build, so a lower
  bound): 29 → 12 ms after a focus change, 39 → 18 ms after a switch (up
  to 14 window-list reads before), 31 → 2 ms at the start of an animation.
  What's left is mostly the border's `setFrame` and the menu bar item.
  Moving the key tap off main wouldn't help: commands run on main.
- Animation: 5–14% of refreshes get no window update (run to run; cause
  not measured), the same before and after that change. Tried, no better
  in single runs with about ±4 points of noise: a display link in place of
  the 8 ms timer, with steps at 0/2/4/6 ms after the refresh (9–22%
  repeats, worst at 0; timer 9%).
- Tried, worse: placing the border before sending the focus request (focus
  4–7 ms later, border no sooner).
- Reading resting frames back (previous section) changed none of this
  (2026-12-18, the commit before against it, same session): windows land
  +18.9 ms after a switch in both (126 switches each; runs of 30 differ
  by ±1.5), the border +21.7 and +21.3; same-app focus border +10.1–10.2
  and +9.8–10.2; a key 8 ms after a switch waits 0.9–3.5 and 1.0–2.2 ms.
- Ordered borders (2026-12-18; see Border above): without Miter running, a
  normal-level window of ours ordered above another app's window stayed
  directly above it and behind anything raised in front (5/5 each, also
  for a background app's window), and the target jumped over it when
  raised itself (0/5). In Miter, read by another process 300 ms after each
  of 360 focus changes, clicks, switches and self-raises (tiles, a floating
  window, a modal-level dialog, inactive borders, overlapping tiles): 360
  directly above. Against cut-outs in the same build: border at
  +9.9–10.8 and +9.5–10.4 ms (same app), +22.2–23.0 and +23.2–23.6 (other
  app); a key 8 ms after a switch waits the same, and so does one 20 or
  30 ms after a focus or switch key, where the order call falls (median
  0.2–0.6 ms, p90 1.2–3.7, max 5.1 in both; 30 pairs × 2 runs each).
- **Another app's window can leave the screen through WindowManager's
  "bridged operations"** (macOS 26+; checked 2026-12-19 on a test window,
  from a process that doesn't own it, SIP on): `SLSSpaceCreate(cid, 1, 0)`
  for a Space of our own, then an `SLSBridgedSpaceAddWindowsAndRemoveFromSpacesOperation`
  (`initWithSpaceID:windows:options:`, options 7) handed to the file-static
  `SLSPerformAsynchronousBridgedWindowManagementOperation` (found by name in
  SkyLight's symbol table, as yabai 7.1.25 does): off the on-screen list and
  on no Space 2.7 ms later, frame untouched, AX still listing it; the same
  operation back to Space 1 returns it in 1.3 ms. When the caller is killed
  (SIGKILL) during the hold the window comes back by itself. The plain
  `SLSSpaceAddWindowsAndRemoveFromSpaces` is still refused (-1342177280).
  Used behind `hide_in_space` (see "Titled windows can't leave the screen"
  above, where what was checked since is listed). Probes and notes:
  research/06-fable (`foreign_space.py`, `space_experiments.py`).
- Other SkyLight writes reach no other app's window, in any form tried: tags,
  level, sublevel, alpha, transform, order, move (plain and in
  transactions); adding one to a Space of our own fails; movement and
  ordering groups with a foreign parent do nothing. `SLSDisableUpdate` is
  accepted, but didn't hold back even our own window's move as another
  process reads it (its effect on compositing can't be read without capture).
- Floating windows' pre-park frames are written to `state.json` as soon
  as they park (`parked`), so a crash or SIGKILL doesn't strand them in
  the corner; saved places also record `floating`. Saved places hold until
  each app has answered once (up to 60 s), for apps busy at start.
- Parked windows never land where asked (macOS keeps 32 px of title bar on
  screen), so parking skips the landing re-check.
- Measure with `probes/bench.py` (workspaces 8/9) and the 'applied …
  (AX from +a to +b ms, logged +c)' log lines.

## Config

- File: `~/.config/miter/config.toml` (TOML). Workspace numbers in rules and keys are **0-based**.
- Extra keys: `animation_curve`, `[settings.border] active_colors/angle/inactive_*`,
  `[settings.layout] master_ratio`.
- Settings window and `ctl set|key|rule` edit the file with `TOMLEdit`:
  one line per change, comments and unknown keys kept, written in place
  (symlinked dotfiles stay symlinks). The file is watched (file-system events) and
  reloads on change (`hot_reload`).

## Security

- `ctl` goes over a unix socket, `~/Library/Application Support/miter/ctl.sock`
  (directory 0700, socket 0600, peer uid checked). Sandboxed apps can't
  reach it; anything that can is the user and could edit the config anyway.
  (It used to be a distributed notification: any app could send commands,
  including writing an `exec` key binding.)
- `ctl` waits for the reply (5 s timeout) and prints it; `quit` answers
  first and exits 50 ms later (it used to exit without a word: "not
  answering", exit 1); a daemon that goes away mid-command is told apart
  from one that's stuck (no test for the first). `miter doctor` asks the
  daemon (it holds the Accessibility grant). SIGPIPE is ignored
  process-wide: a client hanging up before the reply killed Miter
  (`SO_NOSIGPIPE` on the accepted socket wasn't enough).
- `ctl exec` runs only programs passed with `--allow-exec`. Test-only
  commands (`settings snapshot`, `simulate-sleep/wake`, `simulate-hang`,
  `simulate-fault`) need `--test`. The
  login item passes neither.
- Config writes: section names must be dotted bare names; keys and values
  are quoted (newlines can't escape a string). Numbers must be finite and
  < 1e9 (a `nan` would otherwise crash every start under launchd); counts
  are clamped. A read failure aborts the write; writes are atomic (temp
  file + rename on the symlink's target).
- Logs hold app names and window ids, never window titles.
- No screen capture, ever (privacy): no Screen Recording permission, no
  window images. `ctl settings snapshot` renders only Miter's own window.

## Building and running

- `scripts/bundle.sh` → `build/Miter.app`, signed with the local
  "macwm local signing" identity so the Accessibility grant survives
  rebuilds. Ad-hoc signing loses it on every build.
- Dev builds are `dev.miter.dev`; releases (`scripts/release.sh`) are
  `dev.miter`, Developer ID. macOS ties an Accessibility grant to identity +
  signature and never removes it on uninstall: when one identity had both
  signatures, the stale grant showed as on but didn't apply (fix:
  `tccutil reset Accessibility dev.miter`). The launchd label stays
  `dev.miter`: one login item, whichever build it starts.
- Login item: launchd label `dev.miter`, logs to `~/Library/Logs/miter.log`
  (`--verbose`, wall-clock times, 20 MB cap).
- `miter ctl dump` prints the state, the border's geometry self-check and
  the config in use.

## Testing

- `swift test` (LayoutCore, ConfigText); end to end, `python3
  probes/suite.py quick` (the everyday set, ~4 min) or `full` (every test,
  for releases), or names. It builds once, keeps the display awake, stops
  at a locked screen, stops the user's Miter once and puts it back once at
  the end (a test's own clean-up only stops its test copy, `MITER_SUITE`),
  prints one line per test with its time, and checks the user's windows
  are where they were. A single test still runs on its own (`python3
  probes/closecheck.py`) and puts the user's Miter back itself.
- Test copies run Miter's start-up grace periods (15 s, 60 s, the 4 s prune
  tries) at a quarter (`--grace-scale`, test-only; `daemon.GRACE`,
  `MITER_GRACE_SCALE=1` for real time): the tests that wait them out
  (lockstartcheck, fullscreenstartcheck, closecheck, slowappcheck) scale
  their waits by it.
- Borders are checked in the window order as the test process reads it
  (`wmtool stack`, `daemon.border_of`/`border_right`), not by Miter's word.
  `wmtool list` leaves Miter's own windows out.
- `probes/mincheck.py` covers the previous section's behaviour. Its
  helper flags: `--min`, `--min-all`, `--max`, `--snap` (rounds sizes up)
  and the `min` command (changes a minimum while running). `sheet` and
  `child` attach a sheet or a child window to a test window.
  `HelperApp.app` is the helper as a bundle: only a bundle gives a process
  a bundle id (an Info.plist embedded in the binary doesn't).
- A test daemon (`--test`) refuses `ctl close` for a window that was open
  before it started, unless it's a test program's (one beside an
  `--allow-exec` program): a test's cleanup once closed the user's terminal
  (a reused variable name held every window id on screen).
  `restore_user_daemon` does nothing when the login item is already the
  one running: restarting it on a locked screen wiped its layout.
- **Run under `caffeinate -di`**: a sleeping display breaks AX mid-run.
  It keeps a display awake but doesn't wake or unlock one, and on a locked
  screen every AX window list is empty: a Miter stopped there leaves its
  parked windows in the corner (the next start knows their places).
  `daemon.py` refuses to stop the running Miter while the screen is locked
  or asleep: a test can't run there anyway.
- `probes/closeslowcheck.py`: the helper's `--close-hides` (with
  `--yield-to <pid>`), `--close-slow <ms>` and `--close-asks`. A hidden
  border stays in the window list, transparent: `wmtool stack` prints each
  window's alpha last.
- `probes/lockstartcheck.py` starts Miter at a simulated lock screen
  (`--start-locked`, `--start-dark` with the on-screen list empty too;
  both need `--test`), the helpers' AX lists emptied (`axhide`), held past
  every grace period, killed and started again, then unlocked. It can't
  lock the real screen. `fullscreenstartcheck.py` restarts Miter while a
  test window's fullscreen Space is showing.
- Two displays: `globalcheck.py` (shared workspaces, a simulated unplug, a
  restart) and `displaycheck.py` (per display) need exactly two, the second
  on the right. Every other test runs with `mode = "per_display"`
  (`TEST_SECTION_SETTINGS`), starts on the main display (`ctl display main`),
  and the harness puts every display back on the workspace it showed before
  handing back, and the window that was focused (`USER_SHOWING`: read from
  the user's own Miter as a run stops it, applied once it runs again; it used
  to come from the first test daemon, or nothing under suite.py, and the user
  was left on workspace 1): a plain `workspace 1` at clean-up
  acts on whichever display has focus, and with the user's window on the
  external display that was the external one. Tests that read "the
  workspace showing" take the main display's line of the dump, not the last.
- Tests use test windows only (`probes/helper`), on workspaces 6–10,
  never the user's windows; close them by id. They run Miter with a copy
  of the user's config (`daemon.test_config`), never writing the real one,
  and put the user's login item back on exit (even on a crash).
- Input is posted through Miter (`ctl exec wmtool`, needs
  `--allow-exec`): Claude Code's own process isn't Accessibility-trusted.
  Posted keys must release their modifiers or Option/Cmd stick system-wide.
- No screenshots of the screen. Check geometry (dump's self-check, the
  window list) instead; Settings layout via `ctl settings snapshot`.
- Experiments that must not be disturbed by window management run Miter
  as `--exec-host` (manages nothing).

## Code style

- Comments: short and clear; explain *why* only when it isn't obvious, and
  put longer reasoning here. Docstrings on types and non-obvious functions.
- Commits: author `zfleeman`, end with the Co-Authored-By line.
