# Miter — notes for agents

A keyboard-driven tiling window manager for macOS (Swift, SIP on),
configured in TOML. Code comments stay short; the *why*
lives here. Research write-ups, if present, are local only (`research/`, git-ignored).

## Layout

- `Sources/LayoutCore`: pure tiling engine (dwindle, master-stack,
  workspaces, minimum sizes, easing). No AppKit; unit-tested.
- `Sources/ConfigText`: TOML parser and the line-preserving editor
  (`TOMLEdit`), `HexColor`. Unit-tested.
- `Sources/CMiterRuntime`: small C runtime bridge for `AudioWorkIntervalCreate` /
  `os_workgroup_interval_*`, `dispatch_workloop_set_os_workgroup` /
  `dispatch_async_and_wait_f`, `SLSDisplayGetRefreshTiming`'s ABI struct,
  Mach-O SDK major version reading, and `MultitouchSupport` 96-byte `MTTouch`.
- `Sources/miter`: the app. `WindowManager` (main thread, owns the model —
  split across `WindowManager.swift`, `+Layout`, `+Workspaces`, `+Border`,
  `+Commands`), `Workgroup` (shared `AudioWorkInterval` + `dispatch_workloop`
  P-core scheduling & SDK cache), `AppWorker` (one workloop per app: all AX I/O),
  `Border` (`GPUBorderSurface` render-server spring glides + `GPUDimSurface`
  render-server fades), `NativeDimmer` (opt-in crash-journaled
  `SLSSetWindowListBrightness`), `BorderFollower` (dedicated `cid2`
  `806`/`807`/`808` live border thread), `WindowEventMonitor` (isolated
  `cid3` `1325`/`1326`/`1329`/`804`/`752`/`753` lifecycle thread), `SpaceHider`
  (private compositor Spaces), `TrackpadGestures` (opt-in `MultitouchSupport`
  horizontal swipes),
  `DisplayLinkTicker` (dynamic native-Hz 60/120/144/240 Hz `CADisplayLink`
  with off-vblank send-phase alignment), `Hotkeys` (dedicated key-tap thread
  with workgroup pre-wakeup + on-demand mouse tap), `Config`, `SettingsWindow`,
  `Service` (launchd).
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
- Corner parking vs private Space hiding (`hide_in_space`): without private
  Space hiding, titled windows can't leave the screen entirely (a ~1 px strip
  stays); hidden workspaces park windows at a display corner and `ParkingCover`
  paints the wallpaper over the strip (from the image file, no capture). With
  `hide_in_space` (the default since 0.2.0, working again on 27.3.1 via the
  `AssignToSpaces` bridge below; parking is what remains with `hide_in_space = false`
  or after hiding fails) off-workspace windows go into a hidden private Space of
  Miter's own instead (`SpaceHider`):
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
  Tested by `probes/spacecheck.py`; the suite runs this way, and parking with
  `MITER_TEST_HIDING=corner` (run both for a release).
- **macOS 27.3 (`Build 26C62`, verified 2026-12-20, SIP on, unprivileged)**:
  - **Bridged Space operations rejected by `WindowManager.app`**:
    `/System/Library/CoreServices/WindowManager.app` (`bridgedOperationsDisabled` / entitlement checks) now rejects `SLSBridgedSpaceAddWindowsAndRemoveFromSpacesOperation`, `SLSBridgedRemoveWindowsFromSpacesOperation`, and `SLSBridgedMoveWindowsToManagedSpaceOperation` from unentitled clients (`Rejecting bridged window management operation ...`). Direct SkyLight foreign-window mutations (`SLSAddWindowsToSpaces`, `SLSMoveWindowsToManagedSpace`, `SLSSpaceAddWindowsAndRemoveFromSpaces`, `SLSTransactionAddWindowToSpace`, `SLSMoveWorkspaceWindowList`, `SLSMoveWindow`, `SLSSetWindowAlpha`, `SLSSetWindowLevel`, `SLSTransactionSetWindowTransform`) were also verified across distinct signing identities against `CGWindowListCopyWindowInfo` and do not mutate foreign windows unprivileged (`SLSGetWindowBounds`/`SLSGetWindowLevel` reflect local connection cache only).
    - **Unentitled foreign-window Space assignment via `WindowManager.app` `AssignToSpaces` transactions (`Sources/CMiterRuntime/SpaceAssignBridge.m`, verified 2026-12-31 on macOS 27.3.1 `Build 26C91`, SIP on, even from untrusted binaries)**: bridged `SLSBridgedSpace*` ops are disabled, direct `SLS*` foreign Space moves are rights-gated (WindowServer `connection_holds_rights_on_window` rights 4), and `com.apple.windowmanager.dragserver` / `SLSPackagesDragWindowRelativeToMouse` cannot move windows without a real tracked mouse `PKGSession`. The working unprivileged channel is `WindowManager.app`'s own XPC service (`+[WMXPCInterface appServiceEndpoint]` via FrontBoard `BSServiceConnection`): configure with `serviceInterface`, an `interfaceTarget` implementing the 16 `WMXPCClientInterface` no-op selectors, separate `targetQueue`, and non-nil `invalidationHandler`/`interruptionHandler` before `activate` (plain `NSXPCConnection` gets Cocoa 4097; mandatory `setInvalidationHandler:`), then send `WMXPCWindowTransaction` (`setActions:`) via `remoteTarget` `handleXPCWindowTransaction:completionHandler:`. Completion fires on `targetQueue` (~0.3–0.8 ms RPC) — run bridge calls serialized on an internal queue (`miter.space-bridge`), never block `@MainActor` on bridge IPC or `dispatch_sync(gSBBridgeQ)` (`miter_space_bridge_available()` is `dispatch_once`-cached and lock-free after init). A `BSServiceConnection` that is never invalidated executes `BRK #0` in `dealloc`, so always `[conn invalidate]` on every failed setup path and invalidate old connections outside `gSBStateLock`. Generation-guard invalidation/interruption handlers (`gSBConnGen` captured per connection, flags reset BEFORE `activate`, never reset false after `activate`). On `sb_send_actions`, check `dispatch_semaphore_wait == 0` before reading box flags; only `-3` (thrown exception / broken proxy) invalidates current connection for reconnect, whereas `-4` (250 ms reply timeout on a live connection) and `-5` (NSError reply on a healthy XPC connection) NEVER invalidate or reconnect. Construct actions via typed ObjC `alloc`/`init...` messages (never casted `objc_msgSend` `init` — ARC over-releases the `alloc` temporary when `init` returns nil/replacement).
      - **Two-step rule**: register each `wid` key ONCE per connection generation with a lifecycle action (`WMWindowPropertySnapshot` `initWithWindowIdentifier:` key `"miter.space.wid.\(wid)"`, `setCGWindowID:`, `setValidProperties: 0x40`, wrapped in `initLifecycleActionWithType: 2` = `updateWindow`). Batch all NEW `life` actions into one `WMXPCWindowTransaction` FIRST, then send `AssignToSpaces` actions — mixing `life` and `assign` for a brand-new key in one transaction does NOT apply `assign` (`miter_space_bridge_preregister` pre-warms newly adopted windows off-main). `miter_space_assign_batch` batches heterogeneous per-window `AssignToSpaces` actions (including simultaneous show + hide in `SpaceHider.showAndHide` and multi-window `SpaceHider.beginTransforms`) into one `WMXPCWindowTransaction` on P-core workgroup workloops (`miter.space-bridge` / `miter.space-bridge.cb` + `SpaceHider.txnQueue`), returning distinct `-13/-14/-15` pre-assign failure codes (`-3/-4/-5` reserved for post-assign errors) and confirming via a dedicated read-only `gSBCid` with `250 µs` `mach_wait_until` steps and a stack fast-path (`<= 16`). Cached registration is per-connection; `miter_space_bridge_forget(wid)` is async on `gSBBridgeQ` and scheduled on `txnQueue` AFTER final evacuation `miter_space_assign` (so a later evacuation assign never re-registers a forgotten `wid`). Runtime `verifyHidden` defers whole-batch fallback decisions to a `+400 ms` fresh check (verifying `SpaceHider.windowInSpace` before parking/fallback) and re-adds late partial misses; true failure sets `WindowManager.spaceHideFallback` (permanent for the run, gates `usesAppHiding`/`mayHideApps`/`canAppHide` so reload never re-enables app hiding, and re-syncs covers/borders/follower pause at `+0.2 s`; still inside `spacecheck.py` 0.8 s window). `hidesInSpace` bridge availability is cached once per run (`cachedAvailable`/`cachedCompositorAvailable`/`cachedFloatSpaceAvailable`/`cachedTransformAvailable` never probe from hot paths). Bridge `-4` (250 ms reply timeout) NEVER invalidates the connection or triggers duplicate sends (`-3` exceptions only). `SpaceHider.move`/`showAndHide`/`beginTransforms` roll back `privateSpaceOf` ONLY on exact pre-send codes (`-2`, `-3`, `-6` pre-send only via inner `@try` returning `-7` for post-send confirm exceptions, `-13`, `-14`, `-15`, `-20`) — NEVER on `rc == 1`, `-4`, `-5` (assign NSError may be partial in mixed show+hide batches), or `-7`, and per-wid `moveGen` supersedes stale queued ops. Never retry inline on `txnQueue` (shows-only retries dropped hides and 2×250 ms retries starved later moves), and rollbacks NEVER restore `prev` role-Space SIDs that `evictOtherSets`+`scheduleCleanup` already destroyed/pooled (+80 ms) — only restore hidden `space` membership or desktop (`nil`). `beginTransforms` moves borders into `animSid` only AFTER batch assign succeeds, and on pre-assign failure resets `.identity` on failed `sid`s on `txnQueue`, cleans `animSpaces`/`animBorderWindows`, unpause follower, and invokes `onStartFailed` so `WindowManager` places those windows via AX (`onDone`-gated RT `.gpuTranslate` landing also uses `AppWorker.runAfterPending` so teardown starts only after worker.queue applies the landing batch). `endTransform` async border Space restore uses `BorderFollower.syncSpaceIfMatching` (never clobbers newer `targetSpace`). `SpaceHider.showAndHide` verifies mismatched candidates on `txnQueue` (never on `@MainActor`) so a model mismatch can never strand a window in `space`. Border-vs-window arrival: `SpaceHider.show` (`confirm=0`) returns in ~0.7 ms while the window lands on desktop Space 1 **`6.6 ms` p50 / `10.2 ms` p90 / `21.7 ms` max** later, so `switchWorkspace` arms `pendingReveal: Set<WindowID>` for all incoming `spaceHidden` windows (clearing `borderDrawnAt`, detaching `BorderFollower`, hiding border/inactive/dim overlays until confirmed); `flushSpaces` passes `onArrived` woken immediately by `WindowEventMonitor` `1325` via `SpaceHider.revealCond` + `gSBCid` check (bounded `~55 ms` from switch entry, min `8 ms` after XPC send, `80 ms` main failsafe; callback passes only physically confirmed `arrived` wids and `spaceArrivedForHold` removes only those). SkyLight connection thread-safety (verified 27.3.1 disassembly + watchdog stack capture 2027-01-01): `SLWindowListCopyWindowInfo` (`CGWindowListCopyWindowInfo`) and `SLSCopyWindowsWithOptionsAndTags` hardcode `SLSMainConnection` + `SLSConnectionSynchronizeSLSCATransaction` (`_SLSTransactionWaitSource` mach IPC while holding `mainCid` connection lock), which inverts with main's `CA::Transaction` runloop-observer flush (`sls_transaction_commit_ca` -> `SLSConnectionSetLastSLSCATransaction` on `_os_unfair_lock_lock_slow`) causing `~2.6–3.2 s` main freezes that kill test Miters (`--grace-scale 0.25` sets watchdog `seconds = 2.5 s` -> `_exit(3)`) and freeze live switches. Therefore background window-list reads (`WindowManager.onScreenWindows`/`onScreenOrder`/`existingWindowIDs`) MUST use `SkyLight.onScreenWindowList()` (`SLSGetWindowListWithTags(listCid, ..., options: 1)` on dedicated `SLSNewConnection` `listCid` + `SLSGetWindowLevel`/`SLSGetWindowOwner` serialized on `listQueryLock`, `SLSConnectionGetPID` outside lock, `~0.35 ms`) and `SkyLight.allWindowIDs()` (`SLSGetWindowList(listCid, ...)`): verified in 27.3.1 disassembly to have zero `SLSMainConnection`/`SLSConnectionSynchronizeSLSCATransaction` calls, exact `CGWindowList` on-screen/Space parity including Miter's own raw SkyLight border windows, and never including hidden-Space windows (`SLSWindowQueryWindows` with an empty array omits raw SkyLight border windows and marks hidden-Space windows `attr & 1 == 1`, and `SLSGetOnScreenWindowList` still calls `SLSMainConnection` + `SLSConnectionSynchronizeSLSCATransaction`); `SkyLight.isOrderedIn`/`windowMetadata`/`bounds`/`level`/`ownerPID` (`getWindowOwner` only, then `connectionGetPID` outside lock) use dedicated `queryCid` (`isOrderedIn` priming and `bounds` reads share the same `queryCid` shared-memory table so `primeWindowMapping` warm hits still work; never touches `mainCid`); `SpaceHider.startWatchdog` scales `healthyPoll = max(0.25, min(3.0, seconds * 0.4))` so `--grace-scale 0.25` (`seconds = 2.5`) never out-sleeps its own hang threshold while production stays at `3.0 s`; DMG windows with delayed `AXDocument` (`dmgDocPending`) are provisionally floated in both `adoptCreated` and `sync` and re-checked off-main up to 3 × 0.12 s (`recheckFinderVolume` while `!knownDoc`, re-armed across `replaceWindow`, canceled on manual float/scratchpad/remove): stay floating if on `/Volumes/`, tiled via normal tree insert otherwise (honoring saved `floating == false` on restart, capturing `prevFocused`, keeping `speculativeDisplay` settled, never overriding rule-floated/dialogs); `beginTransforms` failure still moves `existing animSpaces` retarget borders to `bm.to` (excluding superseded `meSnap`), marks `clearedEpoch`, calls `onStartFailed` before resetting failed Spaces under `transformCommitLock`; `SpaceHider` `SLSTransaction` commits use its own dedicated `cid` (`SLSNewConnection`), never `mainCid`. Focus-border correctness invariants: (1) Bright border paints when (`activeAppPID == fm.pid || expectedFrontMatches(fm.pid)`, short 250 ms `expectedFront` lease cleared on `didActivateApplicationNotification`) and `!borderUntrackedFocus` — NEVER `!(workers[fm.pid]?.isRegular)` (that left border lit on background accessory windows when Spotlight activated); `didActivate` keeps `borderUntrackedFocus` until `focusChanged` confirms a tracked window so app focus on Quick Look/dialogs doesn't flash the old tile border; (2) `refreshFocus(pid:)` uses `readFocused(andFront: true)` and gates on BOTH `front` and `@MainActor` `activeAppPID == pid` (never `andFront: false` — stale `didActivate` reads must never apply after front lost), while `AppWorker.readFocused` returns `FocusedWindowResult` (`.window`/`.none`/`.error`, `.error` retries once); (3) `putBackIfLeft` invalidates `actualFrames` above the cooldown gate, sets `putBackPaused[wid] = max(..., until)` for sibling windows moving during an active PID cooldown, clears expired pauses/cooldowns before checking `restingFrame`, ignores drags while mouse button 1 is held, and never pauses on user clicks (`lastInput > prev` resets unprompted counters, preserving rapid Zoom chat clicks in `selfresizecheck`): `quickReturns` uses unprompted ≤2.5 s and ±20 px wobble tolerance (DMG scripts alternate `660×400 ↔ 650×390` ~1 s apart), per-PID burst backoff is 4 unprompted put-backs ≤1.5 s apart → 20 s cooldown; **Finder DMG/volume windows are auto-floated on frame 0** (`AppWorker.finderVolumeInfo` reads `AXDocument` + `statfs` `f_mntonname` `hasPrefix("/Volumes/")` ONLY for Finder windows on worker queue, sets `DiscoveredWindow.dmgVolume`, skips `prePlace` when on volume OR Finder `AXDocument` still nil, and `floating` checks `|| w.dmgVolume` at both adopt sites) because DMG `.DS_Store` artwork windows otherwise stretch to a tile, snap back, swap wid on toolbar strip, and wobble ±10 px (4 flickers); `RawAX.inFlight` passes `&inflight` to `outInFlight` (2nd param of `miter_raw_ax_chan_poll`, never `outLastError` — wrong param silently killed 120 Hz backpressure); `AppWorker` `errorCount >= 4` RawAX retirement runs synchronously on EVERY batch before `guard !finals.isEmpty` (deferring to `+25 ms` on `final` only froze non-final animation stretches); (4) `topWindow(at:)` tries `SkyLight.hitTestWindowID(at:)` (~37 µs) first before falling back to `CGWindowList`.
      - **`removingFromSpacesMatching` is `CGSSpaceListOptions` (measured on 27.3.1)**:
        - `mask = 15` (`0xf`) removes from managed desktop AND previous private Spaces, leaving ONLY `spaces` (`targetSid`) — use for `SpaceHider.move` (`mask = 15` leaves `spaces_0xf == [targetSid]`). `mask = 0` adds `targetSid` alongside existing Spaces.
        - **Remove private Spaces ONLY**: pass **empty `spaces` (`targetSid = 0`) and `mask = 11` (`0xb`)** — removes all private Spaces without adding any target. Verified live on `type = 0` desktop Space 1 (`[1, sA, sB]` -> `[1]`, `type 3` private Spaces removed while Space 1 kept; private-only windows land on Space 1). Intended for `SpaceHider.removeFromPrivateSpaceOnly` so native fullscreen (`type = 4`) Spaces are not targeted by desktop move (`bit 4` of `mask 7`/`15` is what Miter's earlier fullscreen probes showed stripping fullscreen); **`type = 4` Space preservation with `mask = 11` is not yet live-tested on an actual `type = 4` Space** (no `type = 4` Space existed on this host during tests and entering native fullscreen would switch the user's active display Space — verify in a second-display or supervised fullscreen E2E session). `mask = 8` alone or `sids=[]` with `mask=8` is a no-op; `mask = 7` removes Space 1 instead of private Spaces. Never use `mask = 15` for private-only removal.
      - **Private Space facts on 27.3.1**: `SLSSpaceCreate(cid, 1, 0)` (`values = NULL`) creates a `type = 3` private Space unprivileged; a newly created private Space is not shown until `SLSTransactionShowSpace` (`HideSpace`/`ShowSpace` + `SLSTransactionCommit(txn, 0)` work ungated on our private Spaces). On `SLSSpaceDestroy` OR owner process `SIGKILL`/exit, WindowServer destroys our private Spaces and returns foreign windows to Space 1 automatically (measured `12.9 ms` after `SIGKILL` of harness with windows in hidden private Space and non-identity transform: on-screen on Space 1 at exact original bounds, identity transform restored). `SLSTransactionSetSpaceTransform(txn, sid, 0, inv)` applies `inv(M)` to compositor screen rect (`SLSGetScreenRectForWindow` shifts by `(dx, dy)` when passed `translate(-dx, -dy)` and scale is inverse) while `SLSGetWindowBounds` (logical bounds) stays unchanged — pass `CGAffineTransform(translationX: -dx, y: -dy)` for `(+dx, +dy)` screen shift.
      - **Space visibility & membership readbacks**: `SLSCopySpacesForWindows` mask `7` = managed Spaces ONLY (returns `[]` while window is in a private Space!), `0xf` = includes private Spaces (`0x9` = desktop+private; `0xff` used in `moveOwnWindows`). `SLSWindowIsOrderedIn` stays `true` under `HideSpace` — check `CGWindowList` `kCGWindowIsOnscreen` (on-screen list) for hidden-in-Space visibility. Never pass a private `sid` to `SLSTransactionSetManagedDisplayCurrentSpace` — `managed_display_set_current_space` calls `__assert_rtn` inside WindowServer on non-`{1,2,4}` Space types / display mismatch and would crash WindowServer.
      - **Runtime probe & feature gates (no OS-version hardcoding for Space hiding)**: `SpaceHider.probePrivateSpaceBridge()` round-trips an invisible `alpha = 0` 1×1 raw SkyLight window owned by Miter (`SLSNewWindowWithOpaqueShapeAndContext` + `SLSReleaseWindow`, never an `NSWindow`) into a temp private Space (`miter_space_assign(..., 15, confirmTimeoutMs: 80)`) and back onto its home Space 1, and verifies both via `spacesFor`. Only then do `available`, `compositorAvailable`, `transformAvailable` enable `hidesInSpace`, `gpu_translations`, `scratchpad_animation` (failures back off 10 s and fall back cleanly to parking/app-hide; `verifyHidden` still re-parks any straggler after 150 ms). Visible windows stay on native Space 1 (`isOnActiveSpace == true`): `usesWorkspaceSpaces` and `clip_self_resizing` default `false`, and `floatingOnTop` is gated on `SpaceHider.floatSpaceAvailable` (`false` on macOS ≥ 27.3 unless `--float-space-pin` is passed) so shown floating windows don't sit in level-1 private Spaces (`isOnActiveSpace = false` risks menu/panel misbehavior). `SpaceHider.move` dispatches `miter_space_assign` on `txnQueue` and confirms private `sid` membership (up to 30 ms) before later queued `stepTranslation` transforms run. Live-verified on 27.3.1 (`SpaceHiderHarness` on level `-5` `.dialog` test windows): `hide` off-screen in `16.7 ms`, `show` back on Space 1 in `10.1 ms`, exact logical bounds unchanged, 20 discrete Space transform steps with border in Space = `0.000 px` border offset error, 300 ms continuous glide + AppKit land + `clearTransformIfLanded` + `endTransform` = `0` snap-backs and exact return to Space 1, `SIGKILL` restore `12.9 ms`. `GPUBorderSurface`, `CAFenceHandle`, `BorderFollower` (`806`/`807`/`808`), `SLSOrderWindow`, `GPUDimSurface`, `SLSWindowIteratorGetResolvedCornerRadii`, and `CADisplayLink` all continue to work identically on 27.3.
      - **Other verified 27.3.1 RE dead ends / gates**: `SLSNewTransition` on `wid != 0` requires `WSCheckWindowRights(rights=4, priv=1)` owner (`1001` unentitled) — no unentitled snapshot/freeze-cover transition over foreign windows exists. Across all 145 `PKGTransaction` opcodes, the only ungated per-window visual `SLSTransactionSet*` on foreign windows is `SLSTransactionSetWindowBrightness` (`0x04`); move/order/alpha/level/shape/event-shape are `CheckWinAccess`-gated and silently dropped by client `SLSTransactionCommit` (return value is garbage `void`, never status). `SLSSetWindowListBrightness` is fire-and-forget MIG `30035` (ungated, global per `CGXWindow`, persists across caller crash/Space switches, resettable by any process with `0.0`) and sets `window_brightness` CAFilter on the window's CA group where `brightness != 0` forces `WSWindowOrSurfaceMustFlatten = true`. Never call `SLSTransactionCommitUsingMethod` methods `0/1/2` after `SLSTransactionGetFencingContext` (`__assert_rtn` on `fencingRequested != 0`), and never call `method 5` (`abort()`).
  - **Hybrid off-workspace app hiding (`[settings] hide_apps`, opt-in since 2026-12-28; was default `true` in 0.2.1–0.4.0)**:
    When private Space hiding is unavailable, any app whose managed windows are ALL off-workspace (and not Finder, not dragging, not fullscreen-pending, not awaiting a new-window slot) is hidden via `NSRunningApplication.hide()` instead of corner parking — zero AX moves, zero 1 px corner sliver, zero `ParkingCover`, and instant tile restoration on `unhide()` (focus runs with `afterFrames: false`). Apps split across the active workspace and a hidden workspace automatically fall back to corner parking (`ParkingCover` sets `disablesDirectTouchSystemGestures = true` on macOS 27.3+). Incoming apps (or Finder on empty workspaces) are activated *before* hiding outgoing apps to prevent focus bounce; `appUnhid` gives Dock/Cmd+Tab activation 60 ms to follow to the app's workspace before parking; `checkParkedExposure` falls back to corner parking if an `appHidden` window stays on screen after 300 ms (frozen app); `rescan` preserves `miterHidden` windows even if an app omits hidden windows from AX; `state.json` (`hiddenApps`), `restoreAndExit`, and `SpaceHider.startWatchdog(onHang:)` unhide all Miter-hidden apps on quit, crash, or hang. When runtime private-Space hiding fails and flips `hidesInSpace = false` ("parking at corners for the rest of this run"), it also sets in-memory `config.hideApps = false` (`WindowManager.swift` verifyHidden fallback, verified by `spacecheck` 17/17) so fallback is pure corner parking rather than flipping `usesAppHiding` on via `hide_apps = true`. Separately, `WindowManager.topWindow(at:)` (pointer hit-test for focus-follows-mouse) handles full-screen (`>= 0.9` display size) `layer != 0` overlays via WindowServer's click-through-aware routing query `SkyLight.hitTestWindowID(at:)` (`SLSCopyWindowRoutingRecordsForScreenLocation`, ~37 µs): it skips a full-screen overlay ONLY when WindowServer's returned `WindowID` differs from that overlay's `wid` (events at `p` go to another window), never by blanket owner whitelist. `screencaptureui` (`kCGWindowOwnerName = "Screenshot"`)'s non-interactive `layer 24` full-screen window (`wid 6098`) was observed non-routing (`WindowID = 8138` underlying Ghostty at `(600,500)`/`(1200,700)` — events route through it while it is non-interactive), so `topWindow` skips it and focus-follows-mouse reaches the windows underneath (`floatcheck` passes with `screencaptureui` running). When an overlay (e.g. interactive Screenshot selection) IS WindowServer's routing `WindowID` at `p`, it is NOT skipped and blocks focus-follows-mouse as an interactive surface should (interactive capture selection itself not triggered due to zero-screen-capture rule; verified non-interactive routing exclusion and skip-only-when-not-routing logic). `screenWideOverlayOwners` (`{"Notification Center", "Siri"}`) is retained only as fallback when routing query returns `nil`. Note `SLSCopyWindowRoutingRecordsForScreenLocation` returns a CFDictionary (`WindowID` top-level key + `Routing Records` array), never a `CFArray`.
  - **Per-app Accessibility trust (`Private.swift` `AXTrust`)**:
    macOS 27.3 introduces per-app Accessibility grants via `kAXTrustedCheckOptionTargetBundleIdentifier` and `kAXTrustedCheckTargetAllApplications`. Startup, `rescan`, and `doctor` check `AXTrust.isTrustedForAllApps()` (distinguishing partial per-app trust from full all-app trust), and `AppWorker.apiDenied` tracks per-app `.apiDisabled` rejections so `miter doctor` names any denied app.
  - **Async AXObserver registration (`AXObserverAddNotificationAsync`)**:
    Verified in `HIServices` ARM64 machine code to share the exact 4-argument ABI of `AXObserverAddNotification` (`(AXObserver, AXUIElement, CFString, UnsafeMutableRawPointer?) -> AXError`, passing `sync = 0` instead of `1`). Resolved via `dlsym` in `WindowManager.installObserver` so registering observers on launching/hung apps never stalls the main thread.
  - **Single-IPC window discovery (`AXUIElementCopyHierarchy`) & off-main WindowServer checks**:
    Verified in `HIServices` ARM64 machine code (`(AXUIElement, CFArray, CFDictionary?, UnsafeMutablePointer<CFTypeRef?>) -> AXError` with options `AXCHAA: [AXWindows]`, `AXCHMD: 1`, `AXCHRE: true`; returns `[AXUIElement: [String: ["value": Any | "error": AXValue(.axError)]]]`). Fetches `AXWindows`, `AXFocusedWindow`, and all 8 `discoverAttrs` per window in a single AX IPC round trip (measured 5.7–10.6× faster on live apps: e.g. Ghostty 9.4→1.2 ms, Messages 9.7→0.9 ms, Finder 15.1→2.6 ms), paired with per-window `resizableCache` in `AppWorker` and automatic fallback to `AXUIElementCopyMultipleAttributeValues` / per-attribute reads (and `failBatch` fault injection). `discover()` also captures `WindowManager.onScreenWindows()` once off-main (eliminating two ~0.9 ms main-thread `CGWindowListCopyWindowInfo` calls per rescan).
  - **27.3 zero-stall switching, `SkyLight.bounds` short-circuits, and 120 Hz resize threshold** (verified 2026-12-20):
    - `AXFrame` (`kAXValueCGRectType`) is readable on macOS 27.3 windows but not settable (`kAXErrorAttributeUnsupported` `-25205`) across Ghostty, Brave, Messages, Finder, OmniFocus, Music, and AppKit test windows; `AXPosition` move-only writes average `0.36 ms` vs `3.7–130 ms` for `AXSize`.
    - `NSRunningApplication.hide()` / `unhide()` (~0.12 ms) and `SkyLight.activateProcess` (`_SLPSSetFrontProcessWithOptions`, ~0.4 ms vs `NSRunningApplication.activate()` 3–18 ms) run off-main through `WindowManager.appSwitch` (`AppSwitchMailbox`, lock-guarded coalescing serial `.userInteractive` queue, never `.sync` on main except `restoreAndExit`) in strict `unhide → activate → hide → callbacks` order, skipping intermediate switches during rapid `Cmd+Tab` cycling, keeping `switchWorkspace` hot paths `0.09–0.45 ms`, pre-parking split-app hidden windows in `unhideApp` ahead of `layout()`, and immediately re-hiding split-workspace apps when their last showing window closes. Windows whose actual snapped frame overhangs the display edge (`restedAs.actual.maxY > d.frame.maxY + 1`) fall back to corner parking because AppKit's `unhide()` constrains overhanging windows back inside the screen (causing an 8 px frame jump).
    - `Hotkeys` attaches its active `CGEventTap` to a dedicated `.userInteractive` thread (`miter.hotkeys`) with an `OSAllocatedUnfairLock`-guarded bindings/state snapshot so AppKit/WindowServer main-thread stalls never delay key swallowing or normal typing (`0.2 ms` median delivery, zero main-thread wakeups on unbound keystrokes).
    - `AppWorker.applyFrames` checks `SkyLight.bounds` (~12 µs) when `lastApplied[wid] == nil` (skipping redundant first-switch writes after restart/unhide and skipping `setSize` on move-only unparks) and at the `+25 ms` landing check (skipping AX readback IPC when WindowServer already confirms the frame within 1 px).
    - `WindowManager.slowResizeMs` is `8.0 ms` (one 120 Hz frame) and `[settings] animate_resizes = false` optionally snaps all resizes in 1 AX write while keeping smooth move-only glides.
    - Also verified non-working unprivileged on 27.3: `SLSProcessAssignToSpace` (returns 0, no-op on foreign PIDs) and `SLSRegisterNotifyProc` (client-side allowlist).
  - **Proposal & passive notify-interest RE (`proposeKey`/`proposeMain`, `SLSRegisterConnectionNotifyProc` wire path, 2026-12-31 on 27.3.1 `26C91`)**:
    - `proposeKeyWindowWithInfo:reply:` / `proposeMainWindowWithInfo:reply:` on `appServiceEndpoint` via `BSServiceConnection` are echo stubs for external callers: `_WMProposeKeyWindowActionInfo` `initWithFromWindowIdentifier:toWindowIdentifier:`, reply `^(NSString *ident, NSError *err)` returns `info.toWindowIdentifier` unchanged + `nil` in 0.1–1.1 ms even for unregistered strings, with zero `makeKeyWindowWithWindowIdentifier:`/`proposeKeyAndMainApplicationResponse:mainWindow:` callbacks and zero `BECAME_KEY`/`BECAME_MAIN` events. Do not use for foreign key/main focus. `retrieveStagesWithReply:` (`^(NSDictionary<NSString *, WMStage *> *, NSError *)`, reply `types` `@?<v@?@"NSDictionary<__NSString__><__WMStage__>"@"NSError">`) does work unentitled (~0.65 ms) and returns Space-ID-string → `WMStage` (`frame`/`safeArea`/`style` only, no window IDs).
    - `SLSRegisterConnectionNotifyProc(cid, cb, type, ctx)` wire path (`0x184a19e44` disasm): adds callback to `conn_ctx+0x38` `CGSConnectionNotifier`, calls `CGSConnectionNotifier::notify()` only on the FIRST callback for each `type` (`CGSConnectionNotifierAddCallback` checks Callout count == 1), which sends MIG `SetConnectionNotifyInterests` (`msgh_id = 30379`, reply `30479`, max `0x400` = 1024 types, `{NDR, count @ msgh+32, types[] @ msgh+36}`) to `cid`'s own Mach port, and sets `"NotificationRecipient" = true` once per connection. Server updates `WSNotifyInterestSet` at `CGXConnection+0x40` (no entitlement check). `SLSRequestNotificationsForWindows(cid, wids, count)` (MIG `30071`, reply `30171`, ≤1024 `wids`, `count` at `msgh+32`) **replaces** (never appends) `conn+0x108` `notified_windows` and gates `_CGXPostWindowNotification` per-window events (`804`, `806`, `807`, `808`, `815`, `816`: 4-byte `uint32 wid` payload). `811` (`DidCreate`) broadcasts to any connection with non-empty `conn+0x108` even if that `wid` is unlisted.
    - Live passive-connection findings (details in local `research/13-hyprland-re/notify_propose/REPORT.md`): `815` (`IsVisible`) and `816` (`IsInvisible`) are delivered on passive `cid` with `SLSRegisterConnectionNotifyProc` + non-empty `SLSRequestNotificationsForWindows` for requested `wids` and fire immediately on both `orderFront`/`orderOut` AND app `hide`/`unhide` (unlike `1325`/`1326`, which track Space membership, not visibility — `orderOut` on transient accessory level-`-5` windows emitted `816`/`815` without `1326`). `1327` (Space created) and `1328` (Space destroyed) arrive globally on passive `cid` with 12-byte `{UInt64 sid, UInt8 isCurrent}` payloads; `post_space_lifecycle_notification` disasm shows `1329` uses the same 12-byte `{sid, isCurrent}` layout and is posted twice per `managed_display_set_current_space` — incoming Space first (`isCurrent = 1`), then outgoing Space (`isCurrent = 0`) (`1329` layout from disasm, not Space-switched live here).
  - **27.3 zero-entitlement lifecycle events, leased EUI, lazy `AXManualAccessibility`, synchronized arrival, and pure-GPU polish (0.3.0, verified 2026-12-23)**:
    - **`SLSWindowIsOrderedIn`** works accurately on foreign shown/hidden windows (`17 µs` median vs `136 µs` single-window `CGWindowList` and `2–26 ms` full list). `AppSwitchMailbox` batches `unhide → activate → direct focus → readiness wait (<= 20 ms via SLSWindowIsOrderedIn + 1325 wake, preserving un-overwritten hides on rapid mashing) → hide` under one lock (`beginBatch`/`commitBatch`), eliminating wallpaper flashes on workspace switches.
    - **`SLSRegisterConnectionNotifyProc`** has zero entitlement checks or ID allowlist on 27.3 (`__XSetConnectionNotifyInterests`): **`1325`** (Space window added `{UInt64 spaceID, UInt32 wid}`) broadcasts globally for Space-managed windows, **`1326`** (Space window removed `{UInt64 spaceID, UInt32 wid}`) fires when a window leaves a Space (`orderOut:` / minimize / close), and **`804`** (`kCGSWindowIsTerminated`) fires synchronously on `release_window`. Isolated onto dedicated `WindowEventMonitor` (`cid3`, `.default` thread) so `BorderFollower.cid2` (`806`/`807`/`808`) stays latency-pure. `804` hides the focused border at 0 ms and coalesces rescan at 15 ms (preserving native tab promotion in `tabcheck.py`); `1326` (coalesced 35 ms + verified `!SLSWindowIsOrderedIn`, guarded against workspace/SpaceHider/appHide transitions) catches `orderOut:` closes (e.g. Mac Catalyst Clock) that neither destroy the window nor emit `kAXUIElementDestroyedNotification`; `1325` wakes `AppSwitchMailbox` immediately, calls `BorderFollower.reorderIfFollowing(wid)` off-main (~20 µs, preventing a busy app finishing `unhide()` late from ordering above its focus border), dispatches at 0 ms per distinct window for cold-launching/AX-retrying PIDs (`fastPIDs`), and catches silent hidden→shown windows after a 12 ms coalesce otherwise (guarded by `inspectInFlight` so it never collides with `kAXWindowCreatedNotification`).
    - **Cold-launch fast discovery & landing-deferred borders**: Cold-launching apps with no windows on screen yet use a 40 ms AX timeout (`AppWorker.discover(launching: true)`) and gentle 0.35 s retry with strict `rescanInFlight` deduplication (plus zero-delay `rescanAgain` follow-up) so `worker.queue` stays idle until `1325` fires; once `1325` sees a window on screen (`launchingOnScreen`), Miter immediately switches to the full 250 ms Mach IPC wait (sitting on the app's runloop port with zero polling sleep gap, cutting Bambu Studio cold-launch tiling from `90.0 ms` → `35–48 ms` and catching VS Code/Zoom pre-appearance via `AXObserver` recovery). Third-party `LSUIElement` / `.accessory` apps (e.g. Flutter's LocalSend) that map a layer-0 standard window via `1325` or activation are adopted cleanly and corner-parked on workspace switch (`NSRunningApplication.hide()` is `.regular`-only). New-window focus uses `afterFrames: true`, `borderPendingLanding` verifies WindowServer bounds off-main (~12 µs) before revealing the border (preventing empty-wallpaper border flashes when Electron/Signal overwrites pre-show `prePlace`, with fast `+55 ms` settle re-apply), `recentlyRemovedAt` excludes dying close-fade windows from `unseen` (preventing false `AXManualAccessibility` triggers on every close), `axNeedsObserver` recovers `AXObserver` even while an attached sheet is showing (Notes/Maps), `onScreenOrder()` syncs live WindowServer window layers (preventing stuck-behind borders on layer-8 modals like Freeform/OBS) and retries while a slow-unhiding window (Weather/Font Book) hasn't ordered in yet, and `AppWorker.close` verifies `AXCloseButton` press via `SLSWindowIsOrderedIn` (+120 ms, sheet-guarded) — removing `orderOut:` Catalyst windows (Clock) immediately when `!isOrderedIn` without waiting on a 250 ms AX timeout, and falling back to `AXMenuBar` Close if still open. `warmResolvedApps()` pre-resolves hotkey apps off-main and `AppWorker.missingMenuItems` negative-caches absent `File › New Window` menus.
    - **Leased `AXEnhancedUserInterface` & lazy `AXManualAccessibility`**: `AppWorker.quietly` reads `AXEnhancedUserInterface` fresh on idle→active lease start (fixing stale cache), holds it `false` across nested/consecutive writes (~220 ms idle timer via `scheduleEUIRestore()`, which re-arms itself while `pending`/priority work remains so `isPark`-only batches that skip `quietly` never leak `EUI = false` or permanently disable Single-Wave/prewarm), and releases leases synchronously on quit/app removal — eliminating 240/s `NSApplicationDidChangeAccessibilityEnhancedUserInterfaceNotification` + Chromium `BrowserAccessibilityStateImpl` churn. Unconditional `AXManualAccessibility = true` was removed from `AppWorker.init` (it forced Electron/Chromium Blink DOM AX serialization on every resize) and is now enabled lazily only when an on-screen window is missing from `AXWindows` or `AXCloseButton` is unavailable.
    - **Ghostty `snappedSize` cache & zero-clamp cross-display moves**: `AppWorker` caches verified cell-snapped sizes `(asked, actual)` (including downward cell snaps) so same-size swaps/unparks skip `setSize` (`SIGWINCH` / Metal re-render) and confirm landing in `12 µs` via `SkyLight.bounds` (honored in `ParallelRawJob` group eligibility too, not just the sequential path). Cross-display moves (detected by max intersection area with cached display bounds) shrink-before-move when both target dimensions fit within the current size (eliminating AppKit `constrainFrameRect:` double-resizes & 160 ms clamp stalls when moving from an external 3008×1662 display to the 1728×1084 built-in display — single-frame atomic landing), move-before-size when growing onto a larger display, perform a synchronous `frame(of: el)` check (`0.15 ms`, healing `pos` before `size`) to kill Display-1-height (`1079 px`) clamps immediately instead of waiting for the `+150 ms` retry, plus a 1-frame (`+8 ms`) cross-display heal for async `NSWindowDidChangeScreenNotification` clamps.
    - **Parallel zero-hop pre-placement & synchronized new-window arrival**: `reserveSlot` stores intent metadata without prematurely shrinking existing tiles into an empty hole. On `kAXWindowCreatedNotification`, `@MainActor` computes the exact target tile on a non-mutating dry-run copy of the layout (`predictNewWindowTile`) and dispatches `inspectCreated` to `frontPriority` (FIFO among front-priority arrivals, ahead of `priority` so multi-window creation order never LIFO-inverts; `WindowManager.inspectInFlight` is a counted per-PID set so overlapping inspections never clear it early, and `adoptCreated` guards `workers[pid] === worker` against zombie adoption after app exit) (with `readFocused` offloaded onto its own coalescing `focusQueue` so focus-change bursts never stall window placement). Once validated (`!dialog`, `resizable`, not a native tab, not routed away by `app_rules`), `inspectCreated` dispatches `adoptCreated` to `@MainActor` (resizing all neighbors and placing the GPU border immediately in parallel) and simultaneously executes the new window's `setSize`/`setPosition` on `worker.queue` with zero extra dispatch hop (`q = 0.0–0.1 ms`, `m = 0.1–0.4 ms`; Ghostty `27.6–44.0 ms`).
    - **Pure-GPU 120 Hz visual polish & zero `@MainActor` stalls**: `GPUBorderSurface` spring-glides smoothly between same-display windows on focus changes (`Spring.focusGlide`, ~145 ms settle, 0 AX IPC, immediate handoff to `BorderFollower` on live move/resize); `GPUDimSurface` crossfades opacity smoothly and orders out (`txnOrder(0, 0)`) at alpha 0; `BorderFollower` maintains off-main `floatingFrames` and suppresses `changed(wid)` for actively animated tiles; `mouseMoved` tap is disabled when `focus_follows_mouse = false`; `CGAssociateMouseAndMouseCursorPosition(1)` kills the 250 ms post-warp HID freeze; `corner(of:)` / `level(of:)` use cached values + deduplicated off-main `fetchWindowMetaAsync` (eliminating 8–16 ms `SLSWindowQueryWindows` freezes on `@MainActor`); `activeAppPID` replaces main-thread `_SLPSGetFrontProcess` calls (10–16 ms stalls); `SkyLight.currentSpaces` uses an event-invalidated 5 s TTL; `ParkingCovers` skips WallpaperAgent XPC when nothing is parked and defers wallpaper rendering off the hot path; `StatusBar` diffs per display/replicant and computes click segments lazily.
  - **App Nap suppression, lock-free border metadata, zero-stall `unhideApp`, and display-disconnect reconciliation (0.3.2)**:
    - **Daemon App Nap suppression**: As an `.accessory` app with no visible `NSWindow`s, Miter itself was throttled into App Nap by macOS (causing 11–22 ms `@MainActor` wake stalls on workspace switches). `main.swift` now holds a `ProcessInfo.beginActivity(options: [.userInitiatedAllowingIdleSystemSleep, .latencyCritical], ...)` token (0% idle CPU, allows normal idle system sleep).
    - **Split `GPUBorderSurface` locks & pre-park border detach**: `GPUBorderSurface` separates nanosecond metadata `stateLock` (`targetWID`, `placeToken`, `liveFrame`, `currentSpace`, `closed`) from off-main `renderLock` (strict `renderLock → stateLock` order) so `@MainActor` never blocks on `CATransaction.flush()` / `SLSWMBridgedWindow` XPC; `performSwitchWorkspace` detaches `BorderFollower` before hiding/parking outgoing windows.
    - **Zero-stall `unhideApp` & cached `canAppHide`**: `AppWorker.isRegular` caches `activationPolicy == .regular` (updated on `didActivateApplicationNotification`, zero `launchservicesd` XPC in `canAppHide`); `unhideApp` checks `BorderFollower.shared.bounds(wid)` (`cid2`, ~20 µs) to skip already-parked hidden siblings (eliminating 58–107 ms App-Napped Ghostty queue stalls and 20 ms pre-unhide waits on same-workspace returns) and batches unparked tiled windows into one `isPark` write; `AppWorker.applyFrames` pre-filters already-parked windows and skips `quietly` (`AXEnhancedUserInterface` IPC) on `isPark`-only batches.
    - **Late-resize, rapid-switch & close-reflow fixes**: `AppWorker` landing checks fall back to `SkyLight.bounds(wid)` and always call `onSettled` even when unreadable (fixing leaked 1.0 s `landingSince` causing 1188 ms late resizes), `settle()` re-applies immediately at +55 ms when `before == nil && wrongOrigin`, `isLanding` failsafe is 0.55 s, `findMenuItem` only negative-caches `missingMenuItems` once `topMenus.count >= 2`, `WindowEventMonitor` (`1325`) filters tiny layer-3 hover tooltips (`lvl == 3 && !isFast && (h < 45 || w < 120)`), and `rescan` / `handleSpaceWindowAdded` skip known `AXHelpTag/` / `/AXUnknown` entries in `loggedSkips`. `hideAppIfEligible` generation-tags its `+150 ms`/`+380 ms` timers (`hideGen[pid]`, invalidated on `unhideApp`), `AppSwitchMailbox` uses direct `SLPSPostShowReq` (`SkyLight.showProcess`, skipping `launchservicesd` XPC on unhide while keeping `NSRunningApplication.hide()` which beat `SLPSPostHideReq` 14.1 vs 21.2 ms in live probes), and `AppWorker.focus` checks `AppSwitchMailbox.isCurrentFocusEpoch` before `AXMain` and `SkyLight.makeKeyWindow` (invalidated on every `focus()`, `focusDesktop()`, and empty-workspace switch) so rapid focus cycling never queues stale `makeKey` bursts or unhides outgoing apps mid-switch. `ParkingCovers.paintWallpaper` runs `NSWorkspace.desktopImageURL`/`desktopImageOptions` off `@MainActor` so cold WallpaperAgent XPC never stalls main. `handleWindowTerminated` (`804`) schedules a 12 ms rescan even when `askToClose` already marked `closing[wid]`, `kAXUIElementDestroyedNotification` coalesces at 10 ms (down from 30 ms), and `AppWorker.close` polls `SLSWindowIsOrderedIn` (17 µs) at +25/+55/+90 ms to trigger an 8 ms rescan as soon as a closing window orders out. `[settings] animate_resizes` now defaults to `false` so `animate = true` sends 1 `AXSize` write (`1` `SIGWINCH` for terminals) instead of 15–28 intermediate resizes.
    - **macOS 27.3 compositor/AppKit walls verified by disassembly & live probes (2026-12-25)**:
      - *Atomic foreign resize*: `WindowManager.app` uses cooperative AppKit XPC (`com.apple.windowmanager.app-service`) + `CAFenceHandle`, not SkyLight freezing. `SLSDisableUpdate` is per-connection only; `SLSWindowFreezeWithOptions` / `SLSDeferredUpdates` / `SLSWindowDirtyRegionSeed` are no-op stubs; `SLSGetWindowResizeState` returns `kCGErrorNotImplemented`; `SLSGetWindowFlushSeed` / `SLSGetWindowLayerContext` are own-process only; `SLSTransactionSetWindowLockedBounds` / `SLSDeferWindowMoveEvents` require WM flags; `NSWindow` has only 6 settable AX attrs (`AXFrame` is strictly read-only). `SLSNewTransition` + `SLSInvokeTransition` (`wid = 0`) works unprivileged with zero Screen Recording permission (`~10 ms` New + `~11 ms` Invoke), but `Transition::CopyUpdateRegion` does not freeze live updates between `New` and `Invoke`.
      - *Pre-map foreign sizing*: `811` (`kCGSWindowDidCreate`) broadcasts globally 50–83 ms before `1325` once `SLSRequestNotificationsForWindows` initializes `conn->+0x108`, but `AppKit` does not service `AXWindows` until after `orderFront` (`1325`), so unprivileged foreign pre-map AX sizing is not possible for arbitrary apps.
    - **Display-disconnect workspace reconciliation & sleep retention**: In `per_display` mode, `displaysChanged()` restores returning displays *before* migrating departing displays (preserving original `(display, workspace)` in `exiled` across chained disconnects like wake phantom displays, stripping non-owned windows from transient `departed[id]`, and reconciling `floating` toggles made while exiled). Each occupied workspace on an unplugged display migrates intact (tree, mode, ratio, `lastFocused`, floating windows) into the same slot if empty on `primary`, else the lowest empty workspace on `primary`, recording `hostWorkspace` in `exiled` for replug restoration. While `screenAsleep || locked`, `rescan()` unconditionally preserves all managed windows and `appHidden`; while `miterHidden` (awake), already-managed windows whose hidden-state AX subrole transiently changed stay kept, and any `appHidden` app losing all tracked windows while alive is explicitly unhidden.
    - **AppKit `unhide()` constrain-frame law for split-workspace apps, dynamic `ParkingCovers`, & new-window slot guards (2026-12-26)**:
      - Verified by 5 ms live probe (`probes/spacecheck.py`) on macOS 27.3: (1) `AXPosition` on an `NSRunningApplication.hide()`-hidden app clamps windows fully inside the display (`(maxX - w, maxY - h)`), AND (2) AppKit's `unhide()` (`SLPSPostShowReq` / `NSRunningApplication.unhide()`) runs `-[NSWindow constrainFrameRect:toScreen:]` on overhanging corner-parked windows even when pre-parked *before* hiding, ripping hidden-workspace siblings back onto screen for a flash. Therefore `canAppHide` only app-hides an app when **every** one of its managed windows shares the same `(display, workspace)`; split-workspace / multi-display apps stay corner-parked behind `ParkingCovers` (zero cross-display flash) and automatically resume app hiding once consolidated back onto one workspace.
      - Chromium/Brave clamps corner-parked windows to `40 px` and Finder to `52 px` vertically (`stripHeight = 56` default, growing monotonically up to `maxStripHeight = 120` within a display layout so workspace switches never bounce `NSWindow.setFrame`). `parkRect` breaks vertical-overlap ties by horizontal X-overlap (`horizOverlap`) so parked windows sit off the outer display edge rather than underneath an adjacent monitor's X span. `ParkingCovers` renders wallpaper immediately off-main (per-display `paintGen`, opaque fallback) and holds covers across workspace switches via versioned `coverClearGen` (`hideRemoved: false` before switch, `hideRemoved: true` in `afterSwitch`).
      - `canAppHide` also skips apps that already have a corner-parked window (preventing trapping overhanging corner bounds inside `hide()`, which triggers `constrainFrameRect:` jumps on unhide) and skips multi-window `new_window` launcher apps (`newWindowMenus`, e.g. `default_browser`, extended to single-display setups on 2026-12-28) so opening a new window never flashes hidden siblings full-screen. When `unhideApp` does run for `handleNewWindow`, it waits on `hiddenWids` (`1325`), immediately parks them (`urgentFront`), and triggers `File › New Window` only after parking finishes. `inspectCreated` moves cross-display new windows off the wrong monitor first (`setPosition` before `setSize`), and `CGWarpMouseCursorPosition` runs off-main on `warpQueue`.
      - `AppSwitchMailbox.drain()` runs its `SLSWindowIsOrderedIn` readiness wait whenever `!toWait.isEmpty && (!toHide.isEmpty || !callbacks.isEmpty)` (preventing empty→app-hidden border flashes) with per-PID `waitWids` pruned on `hide(pid)`.
      - `handleNewWindow` sets per-PID `appSuppressFollowUntil` (extended +300 ms in `adoptCreated` on `takeSlot`) and `shouldSuppressFollow(for:)` checks active `slots[bid]` so activating an existing corner-parked sibling while opening a new window never yanks the workspace. `handleSpaceWindowAdded` (`1325`) defers already-running apps with a working `AXObserver` (`scheduleRescan`, 60 ms with slot / 35 ms without) so `kAXWindowCreatedNotification` -> `inspectCreated` (`prePlace`) always wins while preserving 0 ms cold-launch discovery.
      - `departed`, `exiled`, and `SavedState.displayUUIDs` track displays by persistent `CGDisplayCreateUUIDFromDisplayID` (fallback `String(id)`) with single-callback in-place transfer when macOS re-enumerates a live monitor under a new `CGDirectDisplayID`. Settings includes an **About** pane (version/build, explicit GitHub Releases update check via `AppVersion`, Homebrew upgrade copy, and diagnostics; zero unsolicited network calls).
    - **2026-12-27 engine, `UpdateCycle`, and render-server architecture (empirically verified on macOS 27.3)**:
      - **Real-time P-core scheduling (`Workgroup.swift`, `CMiterRuntime`)**: `launchd`-spawned background agents on battery run on E-cores and stall 67.5% of switches (27/40, `run()` 11.2 / 21.6 / 24.2 ms med/p90/max). Joining `Hotkeys`, `@MainActor`, and `dispatch_workloop_set_os_workgroup` workloops (`AppSwitchMailbox` + every `AppWorker`) into one `AudioWorkIntervalCreate` workgroup with cross-thread pre-wakeup in `Hotkeys` before `dispatch_async` (and bounded 6 ms idle finish) cuts `launchd` stalls from 67.5% → 0.0% (`p = 0.000`), `run()` to 0.69–1.0 ms (92% P-core), and `AX writes` p90 from 17.6 → 4.8 ms. Workloops disallow `dispatch_sync` and use `dispatch_async_and_wait_f` (`Workgroup.syncWorkloop`).
      - **Dynamic native refresh rates & off-vblank send-phase (`DisplayLinkTicker.swift`, `Private.swift`)**: never hardcode 120 Hz; query each display's `maximumFramesPerSecond` (60 / 120 / 144 / 240 Hz) and `SLSDisplayGetRefreshTiming` (`0.17 µs`, `-0.011 ms` accuracy) to shift AX animation sends `+1.0–2.3 ms` past vblank (scaled per refresh interval; cuts missed refreshes from 5.0% → 0.0%).
      - **Zero-stall single-transaction border commit (`SLSTransactionCommitUsingMethod(txn, 4)`, verified 27.3.1 disassembly + live)**: `sls_transaction_commit_ca` (`method 3` and `method 4` share it) sets `fencingRequested=1`, gets `conn->caContext` from `SLSTransactionGetFencingContext(txn)`, and calls `[conn->caContext setPayload:]` -> `CA::Transaction::add_command(8)` into **the thread's current open `CATransaction`**. Therefore `method(txn, 4)` MUST be called **before** `CATransaction.commit()` inside the open `CATransaction` (as `RawWindowAPI.commitFenced` now does), followed by `CATransaction.commit()` + `flush()` + `invalidateFence(fence)` — otherwise T1 commits layers+fences and `method(txn, 4)` creates a separate unfenced T2 carrying `SLSTxn` (splitting border layer frame from window frame: 3.06% wall-time mismatch vs 1.49% with single-commit order). Unlike `method 3`, `method 4` never stores `conn->lastSLSCATransaction` (`conn+0x78`), which otherwise makes the next `SLSWindowIsOrderedIn` run `SLSTransactionWait` (measured `449.6 ms` unflushed vs `0.21 ms` for `method 4`). `method 2` == `method 0` (async MIG), `method 1` = sync MIG; both `SLSTransactionCommit` and `SLSTransactionCommitUsingMethod` return garbage/`void`, and `SLSTransactionCreate` results release via ARC/`CFRelease` (no `SLSTransactionRelease` symbol exists). Also `RawWindowAPI` `liveTrack` move-only uses `SLSTransactionCommit(txn, 0)` directly (`0.50%` vs `2.50%` last-sample mismatch).
      - **Non-blocking reply-port raw `AXPosition`/`AXSize` (`RawAX`, `CMiterRuntime.c` + `Private.swift`, verified 27.3.1 `LC_UUID 84A94587-4A5D-32A3-920B-1D8CCED50C6F`)**: HIServices `AXUIElementSetAttributeValue` is a `msgh_id = 860005` Mach message to `getServerPortFromCache()` from `getClientPortFromCache()` client port via `AXSerializeCFType` for `pos`/`size` double payloads (offsets self-calibrated at init from a probe serialization). `RawAX` creates a per-window dedicated receive right `replyPort`, sends non-blocking with `msgh_bits = 0x80001513` (`MACH_MSGH_BITS(COPY_SEND, MAKE_SEND_ONCE) | COMPLEX`), `msgh_local_port = replyPort`, `MACH_SEND_TIMEOUT` (`timeoutMs = 0` drop stale intermediate `moveOnly` frames when target AX port busy without touching `lastApplied`/`generation`; `timeoutMs = 2` bounded queue for resize steps with per-step sync `setPosition`/`timedSetSize` fallback on non-zero `kr`). Replies (`msgh_id = 860105`, 40 B non-complex, `int32 AXError` at byte offset `36` / `0x24`) are drained non-blockingly before every send/poll and destroyed via `mach_msg_destroy` (`inFlight` decrements ONLY for non-complex `msgh_id == 860105` replies). Kernel pseudo-copyout on `MACH_SEND_TIMED_OUT` rewrites the caller's header `local` byte to `MOVE_SEND_ONCE`, descriptor disposition to `MOVE_SEND`, and replaces `msgh_local_port` with a fresh send-once right; `mach_msg_destroy` alone does NOT release that header send-once right, so `miter_raw_ax_chan_send` always builds from the immutable template into a stack copy and on non-success explicitly calls `mach_port_mod_refs(..., MACH_PORT_RIGHT_SEND_ONCE, -1)` on a returned non-`replyPort` `MOVE_SEND_ONCE` local port (`clientPort` urefs stay 1, zero leaked send-once rights across timeouts — C-verified). `serverPort` holds a +1 send ref balanced on destroy so app exit leaves `DEAD_NAME` instead of a recyclable port number. `miter_raw_ax_chan_matches` compares `pid`, token `CFData` bytes/length and `elemUID` (at `+0x18` app roots hold a four-char tag, never assume a specific value there). `RawAX` computes internal symbol slide as `dlsym("AXUIElementSetAttributeValue") - 0x194a225d4` gated on exact HIServices `LC_UUID` — NEVER `_dyld_get_image_vmaddr_slide` (vmaddr slide mismatch segfaults internal offsets). Guards: `MITER_RAW_AX=0` env kill-switch, per-window cumulative `AXError` reply counter (`>= 4` swept every batch before the `finals` guard drops channel and falls back permanently to public AX for that window), channels dropped on `rescan`/`forget`/`deinit` (`mach_port_mod_refs` on receive right; `MAKE_SEND_ONCE` needs no `mach_port_insert_right`). Sender process must stay alive after bursts (never `exit(0)` immediately after raw sends — Miter's runloop always stays alive). Do not assume public `AXError` `0` == synchronous return (send success = `kr == 0` queued; landing verified by existing `+25 ms` / `settle` / `+150 ms` checks which always use sync AX heals). **Slow-resizer gate for `pos+size`**: raw non-blocking back-to-back `pos`+`size` is used ONLY when the app's learned `resizeCostEMA` (`timedSetSize` wall ms of `.success` writes ONLY — failed/timeout writes never enter EMA, and RawAX pauses every ~24 raw size writes for a sync sample so EMA cannot freeze below 12) is in `(0, 12.0)` ms — first resize uses sync to learn it. Non-timeout send failures (`kr != 0 && kr != MACH_SEND_TIMED_OUT`) retire the channel and add `wid` to `rawFailedWids` (so it never recreates channels at 120 Hz on a dead port, and non-final `moveOnly` falls through to sync `setPosition`); `timeoutMs: 0` `MACH_SEND_TIMED_OUT` still intentionally drops the intermediate `moveOnly` frame. Measured on real `AppWorker` (6 windows, 3 PIDs): on `normal` and `snap23` raw cut `applyBody` worker time from `26.0 → 12.0 ms` and `23.4 → 10.3 ms` and `half` from `2–3/72 → 1/72` at equal `landFromSubmit` (`40.9 ms`), but on `slow20` (20 ms `setFrameSize` stall) unblocked raw `pos+size` split frames (`half` `31/72` vs `2/72` primed sync — sync `timedSetSize` blocks until the app's slow size commit). Non-final `moveOnly` steps still use raw `timeoutMs: 0` on ALL apps (no `setSize` so zero pos/size split, cutting `moveOnly` worker occupancy from `218–233 ms` to `90–99 ms` across 24-step bursts).
      - **Per-window `UpdateCycle` priming, `.via` teleport removal, and vacate-first ordering (`AppWorker.swift`, 27.3.1 re-verified on 60 Hz)**: priming window 1 only (`batchPrimed`) leaves other windows' `UpdateCycle` unopened — priming EVERY combined move+resize window individually (`primeUpdateCycle` 1 px `AXPosition` nudge distinct from `cur` and `target` via `primeNudgeRect` right before its own `pos` + `size`, now also when `final: false` since `animate_resizes = false` submits its up-front resize with `final: false`) measured **0.00% `halfVBL`** vs `7.83%` batch-primed and `41.5%` unprimed non-final. `.via` (chosen by `MovePlan.make` when both `oldThere` and `newHere` miss `own`) teleported the window to an intermediate `(vx, vy)` in **47.9% of refresh intervals even with `final: true`** because `.via` never opened `UpdateCycle`; in `AppWorker` `MovePlan.resizePlan(..., allowDirect:)` keeps multi-monitor seam-safe `.sizeThenMove` intact and upgrades both `.via` and safe single-display `.sizeThenMove` to a per-window primed `.moveThenSize` on SDK ≥ 26 (`isSDK26Cached()`) when `oldThere` has no `others` overlap and passes outer-edge titlebar/visible-area bounds (primed safe `.moveThenSize` measured `0%` `.via` teleports and `0.00%` `halfVBL`); off-screen-target `.via` fallbacks still prime once first (`viaVBL` drops ~48% → ~11%). `VacateOrder.indices` (`LayoutCore`) orders same-batch items so a window vacating rect `X` runs before another enters `X` while always picking from the lowest unfinished rank tier (so even a 3-cycle in rank 0/1 can never let a rank-2 park run ahead of it). `fastTracks` in `DisplayLinkTicker` drives both `.ax` move-only AND `.gpuTranslate` tracks (via `SpaceHider.stepTranslationsDirect` + `armTransformLandingDirect`) on the RT thread, removes landed tracks individually into `pendingLanded` (acknowledged via `ackFastLanded` so sibling tracks never pause and `takeFastTracks()` never drops a landed track), skips `CADisplayLink` on `<= 60 Hz` displays when `RTPacer` owns timing (using a lightweight `VRRKeepalive` RunLoop on `> 60 Hz` VRR displays), and reconciles via shared `reconcileFastMoveSync`. Cross-app layouts still dispatch slowest-app-first (`resizeCostMs × resizingCount`). Same-app multi-window **`final: true`** fast-resizer resize groups (`isSDK26 && resizeCostMs < 12 ms`, `>= 2` eligible direct `.moveThenSize` items with `final == true`) dispatch their per-window primed raw `pos+size` **concurrently** from `queue` via `DispatchQueue.concurrentPerform` (`ParallelRawJob` RAII box pre-fetches `RawAX` channels and precomputes `primeNudgeRect` on `queue` so worker threads touch only thread-safe `RawAX.send*`; if a window's prime `nudge` send fails (bit 4), target `pos+size` is NOT sent from its thread and `AppWorker.applyParallelFallback` replays sync `primeUpdateCycle` BEFORE `pos` and `size` on `queue`; if target `sendPos` fails (`k1 != 0`), raw `sendSize` is NOT sent and fallback replays `pos+size`; bit `0x100` is checked BEFORE supersede retirement, `lastApplied` is updated on clean success, and `(st & 6) == 0` gates clean completion). Non-final (`final: false`) frames stay on the sequential per-window primed path. Live `priorVBL` unequal-swap test on real `AppWorker` (`final: true`, `N=20` runs/config, repeated across two builds): parallel raw measured `halfVBL = 0.0%` in both runs and `tornVBL = 20.17%` / `17.86%` vs sequential primed sync `tornVBL = 29.76%` / `30.83%` — and `final: false` primed sync measured `halfVBL = 0.0–1.67%` (vs `41.5%` unprimed non-final baseline), with user windows unchanged (`{}`).
      - **Instant close reflow & early neighbor pre-move (`WindowManager.swift`)**: `804` (`handleWindowTerminated`) hides the focused border immediately, keeps `wid` in the tree at `+12 ms` and runs `rescanNow` → `sync` so `sameFrame`/`replaceWindow` handles late native-tab promotion before any removal (`tabbedPIDs`/unreliable path rescans at `15 ms`), with a `+0.22 s` `removeWindows` ceiling (`< 0.25 s` worst-case removal, well inside `closecheck.py` `<0.5 s`); `onCloseGone` on `tabbedPIDs` apps also routes through `rescanNow` rather than blind `removeWindows`. On reserved-slot `kAXWindowCreatedNotification`, other-app neighbors start moving in parallel with `inspectCreated` (rolled back if `adoptCreated` rejects), and native-tab checks verify `SkyLight.isOrderedIn != true`.
      - **Additional SkyLight helpers (`Private.swift`, `WindowEventMonitor.swift`)**: `1329` (`kCGSNotificationCurrentSpaceChanged`) invalidates the Space cache immediately; `752`/`753` track Secure Text Input; `_SLPSSetFrontProcessWithOptions` passes `0x800` (`dontUnhide`) when activating outgoing/hiding PIDs; `SLSEventIsAppUnresponsive` (~11 µs) fast-skips hung apps; `kSLMenuBarTrackingIsActive` (~13 µs) guards `focus_follows_mouse` while a menu is open; `SLSRegisterConnectionNotifyProc` primes `806/807` routing on newly managed windows; `ParkingCover` skips static wallpaper paint when macOS's `com.apple.wallpaper/Store/Index.plist` uses an aerial/video provider.
      - **One-commit render-server animations & optional dimming/input (`Border.swift`, `NativeDimmer.swift`, `TrackpadGestures.swift`)**: `GPUBorderSurface` focus glides (matching exact `Spring.focusGlide` physics + per-axis velocity carry on retarget) and `GPUDimSurface` crossfades run as single fenced `CASpringAnimation` / `CABasicAnimation` commits inside our `CAContext` with dynamic `CAFrameRateRange` (60/120/240 Hz) — zero `CADisplayLink` wakeups. Optional `[settings] native_dim = true` uses `SLSSetWindowListBrightness` with fail-closed crash-recovery journaling (`~/Library/Application Support/miter/dimmed.json`, always recovered on startup). On 27.3.1 `window_brightness` lives on the window's own CA group so it moves with the window (zero overlay lag), while `NativeDimmer` `sync` batches all restores and dims in one array (server schedules `CGXScheduleUpdateAllDisplays` once). Because `brightness != 0` forces WindowServer flattening, `updateDimOverlays` now keeps native dim **steady during animations, drags, and workspace transitions** (only `NSApp.isActive` still suspends native dim; `GPUDimSurface` overlays still hide during animations because overlays don't ride the window's CA group) — eliminating twice-per-animation unflatten/reflatten churn and undim→dim flash. Journal entries now store `{wid, pid}` (`ownerPID` looked up off-main on `NativeDimmer.queue`); `recoverFromPreviousRun` skips resetting a `wid` whose current owner PID differs from the journaled PID (backwards-compatible with legacy `[UInt32]` journals). The journal is written once before darkening with the real `ownerPID` map for `journalSet` and rewritten after applying only when `toRestore` is non-empty (using `targetPids`, never default `-1`), and `clear` passes `remPids` so surviving entries keep their PIDs (verified by 6-case `NDTest` harness on alpha-0 raw windows with temp journal path: initial sync, swap sync, clear, PID-mismatch recovery skip, legacy format decode, and `restoreAll` all passed; user's real `dimmed.json` untouched). `restoreAll(sync: true)` remains only on `restoreAndExit` so exit blocks until neutral brightness is sent. Optional `[settings] trackpad_gestures = true` uses dynamically loaded `MultitouchSupport.framework` (`MTDeviceCreateList` + `MTRegisterContactFrameCallback`) with alignment haptic feedback.
    - **Screen-share picker exclusion, corner-park default, and cover/Settings fixes (2026-12-28)**:
      - **Zoom picker & overlay exclusion (`Border.swift`, `SpaceHider.swift`)**: Zoom's custom picker (`ZoomUnit.framework` `+[ZMCaptureHelper getWindowInfo:]`) enumerates windows via `+[NSWindow windowNumbersWithOptions:]` and ignores `kCGWindowSharingState` and standard transient/Exposé tags. Adding SkyLight tag bit 36 (`1 << 36`) to `RawWindowAPI.overlayTags` (alongside `SLSSetWindowSharingState(0)` for `SCContentSharingPicker`/`SCShareableContent`) excludes `GPUBorderSurface` and `GPUDimSurface` from `windowNumbersWithOptions:` cross-process at `level = 0` while preserving exact `SLSWMBridgedWindow` z-ordering and `CGWindowListCopyWindowInfo` visibility for Miter's ordering and probes. `SpaceHider.probePrivateSpaceBridge()` uses a raw `SLSNewWindowWithOpaqueShapeAndContext` + `SLSReleaseWindow` instead of an `NSWindow`.
      - **`ParkingCover` persistence and artifact-free strip presentation (`ParkingCover.swift`, updated on 27.3.1)**:
        - `w.canHide = false` keeps active covers immune to `SettingsWindow` closing via `NSApp.hide(nil)`. Hidden covers (`alphaValue = 0`) now also `orderOut(nil)` (`show(_:want:false)` and `hideAll`), and `prepare` does NOT order covers front — covers only `orderFrontRegardless()` inside `show(want: true)` while keeping default `sharingType` (so idle invisible level-3 windows never sit on every Space, and `NSApp.hide` cannot order out active covers).
        - **Paint-before-show in the same main block**: `update`/`show(want: true)` never sets `alphaValue = 1` while the cover's painted strip geometry (`paintedGeom`) differs from its placed geometry (`wantGeom`) or before any strip/fill paint has completed. The `DispatchQueue.main.async` completion of `paintWallpaper` sets `layer.contents` (or wallpaper `fillColor` background when decode fails or dynamic wallpaper is active — never initial pure black), updates `paintedGeom`, and raises `alphaValue = 1` **in that same main-actor block** iff `lastParked[id] != nil` (and `paintGen[id] == gen`). This eliminates black-rectangle cold-paint flashes and stale/stretched wallpaper strips after height/corner changes.
        - **Bounded ImageIO decode + cache**: `renderStrip` reads source `PixelWidth`/`PixelHeight` and caps `kCGImageSourceThumbnailMaxPixelSize` to `min(displayPixelMax, nativePixelMax)` so a 3840 px 12 MB PNG is never asked to thumbnail at 5760 px, and caches up to 3 decoded source `CGImage`s (`imageCache` under `NSLock`) so height/corner strip re-renders are sub-millisecond crop+draws instead of re-decoding the PNG.
        - **macOS 27.3.1 `Index.plist` dynamic wallpaper lookup**: on 27.3.1 `AllSpacesAndDisplays` has `["Type", "Idle"]` (no `"Desktop"` key — the old `allSpaces["Desktop"]` lookup always returned `false` on 27.3.1!). `usesDynamicWallpaperProvider(forDisplayID:)` (`hasDynamicWallpaperProvider(root:displayUUID:)`) inspects ONLY this display's user-specific entry `Displays[displayUUID]` and checks `Provider` substrings (`aerial` [covers both `aerial` and `aerials`], `video`, `macintosh`, case-insensitive; static `com.apple.wallpaper.choice.image` returns `false`), consulting `SystemDefault`/`AllSpacesAndDisplays` templates ONLY when no user-specific entry exists — never scans other displays or templates first (an aerial `SystemDefault` on a static-wallpaper machine would otherwise paint false solid bars). For dynamic wallpaper users the cover uses `NSWorkspace.desktopImageOptions` `fillColor` (or `0.08` gray fallback) instead of a stale static image.
        - **Exposure checks never dropped on `settleUntil`**: `WindowManager+Workspaces.swift` `checkParkedExposure` now reschedules itself (bounded `settleRetries < 20`) and calls `applyCovers` when blocked by `settleUntil` (and guards `!screenAsleep && !locked` rather than `!screenUnreliable`, which includes `settleUntil` and made the settle retry branch unreachable) instead of returning early and abandoning the straggler check. On 27.3.1, private Space hiding (`hide_in_space` working via the `AssignToSpaces` bridge) bypasses corner parking for off-workspace windows entirely, eliminating corner slivers and covers on normal multi-workspace use.
      - **Corner-park default with automatic unparkable-app fallback (`Config.swift`, `WindowManager.swift`, `WindowManager+Workspaces.swift`, `AppWorker.swift`)**: `[settings] hide_apps` now defaults to `false` when private Spaces are unavailable so off-workspace windows stay `on = 1` (available in Zoom/screen-share pickers) and avoid AppKit `hide()`/`unhide()` floating/launcher flashes. `AppWorker.isAlreadyCornerParked` checks the window's target display ID (matching `WindowManager.isCornerParked`), `scheduleDisplaySettle` unifies post-wake and post-display-change rescan + `reparkExposed` (rescheduling if `settleUntil` extends), and two-stage `checkParkedExposure` re-parks exposed windows and automatically marks only responsive edge-clamping apps (e.g. Bambu Studio) in `unparkablePIDs` to fall back to `hideAppIfEligible` (`mayHideApps`, watchdog always armed, preserved across `handleReload`), while leaving frozen apps to retry parking on thaw. For opt-in `hide_apps = true`, `canAppHide` keeps `newWindowMenus` launchers corner-parked on single-display setups too and `performSwitchWorkspace` parks outgoing floating windows whenever their workspace also has corner-parked tiles (lone floating windows still app-hide). Settings (`SettingsWindow.swift`) exposes every active config key with full parity.
    - **RT pacing, asymmetric `MovePlan`, parallel focus, 806-driven switching, & clamshell retile (2026-12-28 Wave 1–2)**:
      - **Real-time off-`@MainActor` animation pacer (`DisplayLinkTicker.swift`, `Private.swift`, `Easing.swift`, `WindowManager+Layout.swift`)**: dedicated `THREAD_TIME_CONSTRAINT_POLICY` + `mach_wait_until` `RTPacer` thread (`4–6 µs` wakeup jitter unprivileged) anchored to `SLSDisplayGetRefreshTiming` (`1.33 ms` @ 120 Hz, `3.0 ms` @ 100 Hz, `2.0 ms` @ 60 Hz — `4.17 ms` @ 60 Hz measured worst in the 27.3.1 cross-app phase sweep with `31.9%` tornVBL / `20.8%` halfVBL / `18.1 ms` p90 landing spread vs `18.0%` tornVBL / `3.7 ms` p90 at `vbl + 2 ms`; `AppWorker` resize headroom `postVBLNS` also `2.0 ms` now — `1.0 ms` @ 144 Hz, `0.83 ms` @ 240 Hz unchanged). Pure `moveOnly` tracks step `SpringRect` + tail-only `Rect.quantizeMoveOnly` directly on the RT thread with zero `@MainActor` wakeups until landing (epoch-gated `fastGen`/`awaitingFastLand`), cutting 120 Hz `equal_swap`/`unequal_swap`/`ghostty_equal_swap` repeats to `3.7%`/`1.1%`/`2.6%` (`0` tail repeats, `0.0 ms` spread).
      - **Zero-clamp `MovePlan` & outer-edge shrink `0%` half-done (`Geometry.swift`, `AppWorker.swift`)**: `MovePlan.make` eliminates edge-clamp stalls via `.via` (`split_toggle` `174→21 ms`, Ghostty `204→34 ms`) and allows outer-edge `.moveThenSize` shrinks (`allowOverhang: true`, backed by `__NSMakeWindowVisible` `>= 40 px` titlebar rule, strictly disabled on multi-monitor seams) paired with golden-zone `mach_wait_until` vblank headroom (`ghostty_resize_200` half-done `38.5% → 0/10`, `30/30` clean). Confirmed-false `AXEnhancedUserInterface` is leased for 2 s, hung-app `drain()` yields cleanly instead of spinning (putting deferred `afterFrames` closures back at the front of `deferred` to run only AFTER deferred frames apply, and merging older non-`moveOnly` size intent into newer pending `moveOnly` items on re-enqueue), `commitFenced(method 4)` is serialized by global `commitLock` across main/`Border.queue`/`cid2`/`dimQueue`, and `Border.orderAndGlideServer` coalesces into one `commitFenced(method 4)` commit (`1.38 / 4.01 ms` border glide start).
      - **Parallel dual-pipe cross-app focus & `0x120` event record (`Private.swift`, `AppWorker.swift`, `WindowManager+Border.swift`, `CtlSocket.swift`)**: fixed `SLPSPostEventRecordTo` buffer from `0x100` to `0x120` bytes (matching `_SLEventRecordCreateData`), pre-woke `Workgroup` in `CtlSocket`, dispatched focus ahead of border glide XPC, moved focus off `worker.queue` onto `focusQueue` + shared `frontFocusWorkloop`, ran `_SLPSSetFrontProcessWithOptions` (`wid = 0` on single-window apps without native fullscreen so AppKit skips `_setMouseActivationInProgress:YES`, `wid = target` on multi-window apps) concurrently with `AXMain` + make-key (`KEYWIN` `23.9 → 11.1–14.7 ms`), and skipped duplicate `SetFront` in `AppSwitchMailbox`. Keep `AppWorker.focus` on `focusQueue` as written (`!frontFirst` inline `AXMain` + `makeKeyWindow`, cross-app `frontFirst` parallel overlap): routing `!frontFirst`/`el == nil` onto `frontFocusWorkloop` was benchmarked on 27.3.1 and REGRESSED focus p90 (`5.6 → 9.0 ms`) and workspace-switch settle (`18.5 → 25.5 ms`), so M8's workloop reroute was reverted.
      - **806-driven `SwitchStage`, multi-app Single-Wave, `.flagsChanged` pre-wakeup, & clamshell wake fix (`BorderFollower.swift`, `Hotkeys.swift`, `WindowManager.swift`, `WindowManager+Workspaces.swift`)**: permanent `cid2` subscription + tokenized `806` arrival waiters + cancellable strict-timer vblank-aligned Stage-2 park release (`0/75` wallpaper flashes; multi-app warm `moveOnly` switches release incoming & outgoing together past WindowServer's post-vblank composite pass); press-edge `.flagsChanged` wakes hidden corner-parked apps via `AXEnhancedUserInterface` Mach QoS vouchers 40–100 ms before the digit key (only when non-warm candidates with `needsPrewarm` exist start the `Workgroup` burst; EUI-read errors and EUI-`true` results back off via `euiPrewarmBackoffUntil` without writing `euiWarmUntil`, so `isWarmForSingleWave` still means confirmed EUI-false and erroring apps never stall `worker.queue` at 2.5 Hz); `learnMinSize` guards `!screenUnreliable`, `putBackIfLeft` guards `!screenAsleep && !locked`, and `retileShowingIfOffTarget` retiles showing windows immediately on unlock, `+0.5 s` after `displaysChanged`, and at `+3.2 s` display settle.
- **Focus** = set `AXMain`, then `_SLPSSetFrontProcessWithOptions`
  (0x200 user-generated) + two `SLPSPostEventRecordTo` make-key records
  (their point is −1,000,000 in four doubles at 0x10-0x2F, as yabai writes
  it since #2816: the 0xFF/NaN fill before can be sanitized, ended file
  drags and dropped Chromium app shims, per alt-tab and Loop).
  Make-key alone doesn't switch between two windows of one app. Costs:
  AXMain ~0.8 ms, make-key ~6.9 ms; end to end, see Performance.
- **Always-on-top floating windows, tile clipping, workspace Spaces, and
  compositor animations (`SpaceHider`, macOS 26+, SIP on, unprivileged)**:
  WindowServer lets an unprivileged process own shown private Spaces
  (`SLSSpaceCreate(cid, 1, 0)`) and control their level, clip region,
  visibility, and affine transform via `SLSTransaction*` (run off-main on
  `SpaceHider.txnQueue`, serial `.userInteractive`, so main hot-path stays
  < 1 ms). Moving foreign windows uses `SLSBridgedSpaceAddWindowsAndRemoveFromSpacesOperation`
  (options mask `7` only removes managed desktop/fullscreen/system Spaces,
  never private `type = 1` Spaces — leaving a private Space also requires
  explicit `SLSBridgedRemoveWindowsFromSpacesOperation`, and `SLSRemoveWindowsFromSpaces`
  for Miter's own border windows). On `SIGKILL` or abnormal exit,
  WindowServer destroys all private Spaces owned by Miter and returns every
  foreign window to desktop Space 1 automatically.
  - **Floating on top (`floating_on_top = true`)**: showing floating windows
    live in a shown private Space at `SLSTransactionSetSpaceAbsoluteLevel = 1`
    (permanently above all level-0 tiles and strictly below the macOS menu
    bar, zero focus-hopping). A window's border must live in the same Space
    (`SpaceHider.borderSpace`) to order directly above it.
  - **Hard compositor tile clipping (`clip_self_resizing = false` default,
    opt-in or enabled by `--compositor-effects`)**: a tile that self-resizes (e.g. Zoom
    opening chat) can be latched into a per-window shown level-0 private Space
    clipped via `SLSTransactionSetSpaceShape` to its exact tile rect (padded
    outward by `borderWidth` while bordered so the ring isn't clipped),
    preventing even 1 frame of overflow onto adjacent tiles. Off by default
    for the same macOS 27.2.1 `isOnActiveSpace` / popup-menu reason as
    `workspace_spaces`.
  - **Per-workspace compositor Spaces (`workspace_spaces = false` default,
    opt-in or auto-enabled with `workspace_transition != "none"` / `--compositor-effects`)**:
    one private Space per `(display, ws)` switched atomically via
    `SLSTransactionHideSpace` + `ShowSpace` on `txnQueue` (0.33 ms, zero XPC
    on switch). **Why off by default (verified on macOS 27.2.1):** keeping
    *active* workspace windows only in a private Space (`type = 3`, removed
    from Desktop Space 1) causes AppKit to report `NSWindow.isOnActiveSpace = false`
    and omits those windows from `NSWindow.windowNumbers(options:)`, which breaks
    Chromium/Brave popup menu hit-testing (`AXWindow/AXUnknown` bubbles). With
    default `hide_in_space = true` + `workspace_spaces = false`, active windows
    stay natively on Desktop Space 1 (`isOnActiveSpace = true`), off-workspace
    windows hide in Miter's private Space (~3.6 ms XPC, zero AX writes), and
    `focus(..., afterFrames: !hidesInSpace)` lands immediately.
  - **GPU compositor stack (defaults: `hide_in_space`,
    `gpu_translations`, `scratchpad_animation`; optional `close_animation`,
    `clip_self_resizing`, `workspace_spaces`, and visual extras via `[settings]`
    or `--compositor-effects`; tested by `probes/compositorcheck.py`)**:
    - **ProMotion 120 Hz `CADisplayLink` + analytical springs (`DisplayLinkTicker.swift`,
      `LayoutCore/Easing.swift`)**: `NSScreen.displayLink(target:selector:)`
      with `preferredFrameRateRange(80...120, preferred: 120)` locks ProMotion
      to 120.0 Hz (8.34 ms) during motion and drops back to idle on stop.
      Closed-form critically damped / underdamped `Spring` / `SpringRect`
      preserves exact velocity across mid-flight retargets.
    - **Pre-warmed Space pool (`SpaceHider.spacePool`)**: recycles up to 6
      idle private Spaces, eliminating the ~808 µs `SLSSpaceCreate + Destroy`
      cost (bridged move lands in 0.9 ms min / 3.6 ms mean).
    - **Dual-Space GPU workspace transitions (`workspace_transition = "none"`
      default, or `"fade" | "slide" | "slidefade"`)**: animates outgoing +
      incoming `wsSpaces` via `SLSTransactionSetSpaceTransform` +
      `SLSTransactionSetSpaceAlpha` (8.3 µs/frame) + hard display clip
      `SLSTransactionSetSpaceShape` in ONE 45 µs/frame transaction, 0 AX
      writes, interruptible mid-flight, with borders inside `wsSpace` gliding
      in 0.000 ms lockstep.
    - **Translation-only GPU moves (`gpu_translations = true`, default)**: pure
      translation (`sx = sy = 1`, zero text stretch) for equal-size swaps,
      moves, and slow-resizer slides, placing the focused border inside
      `animSid` for 0.000 ms hardware lockstep (`BorderFollower`'s `806`/`807`
      handler clears the transform to `.identity` before the next vsync on
      landing) while keeping crisp 1:1 native AX reflow + `CAFenceHandle`
      fenced GPU border for resizes. Non-uniform GPU scaling (`--compositor-animations`)
      and legacy `--border-cutouts` / `--border-no-follow` were removed.
    - **Level-2 Scratchpad (`scratchpad_animation = true`) & Opt-in `Meta+W`
      Close Pop-Out (`close_animation = false` default, enabled by `--compositor-effects`)**:
      scratchpad lives in a dedicated `AbsoluteLevel = 2` Space (strictly below
      menu bar `level 2147483646`) with 120 Hz spring slide+fade; when opted in,
      `Meta+W` plays a 115 ms uniform scale (`1.0 → 0.94`) + alpha pop-out on a
      pooled `level = 1` Space before AX close and aborts immediately if the app
      spawns a confirmation sheet/modal (`kAXSheetCreatedNotification` /
      `kAXWindowCreatedNotification`). Off by default so closes are instant and
      confirmation modals (e.g. Zoom End Meeting) never vanish and snap back.
      close (recovering cleanly at 1.05 s if the app keeps the window open,
      e.g. unsaved document sheets).
    - **Pure-GPU `dim_inactive` (`GPUDimSurface`) & Border Glow (`glow_radius`)**:
      `dim_inactive` places a zero-padding dark continuous-squircle `CAContext`
      overlay directly above unfocused tiles via `SLSWMBridgedWindow` (~18 µs,
      no wallpaper bleed, no Space moves); `glow_radius` renders a native
      `CALayer` shadow halo inside `GPUBorderSurface`'s outer margin.
  Tested by `probes/compositorcheck.py`.
- **Border (`Border.swift`, `BorderFollower.swift`)**: a pure GPU `CAContext`
  raw SkyLight window (`SLSNewWindowWithOpaqueShapeAndContext`,
  `backingType = 5`, `options = 0xd`, `tags = 1 << 32` `kCGSWindowTagWMManaged`,
  ~2.4 KB compositor footprint, zero CPU backing store, zero `NSWindow`).
  Because `CGXWindow::shape_window` skips `_CGXBackingStoreResize` when
  `backingStore == NULL`, live resizes avoid the ~8.1 ms backing-store vblank
  stall entirely. `CAContext` (`ignoresHitTest: true`, `coordinateOrigin:
  "bottomLeft"`) hosts a `CAGradientLayer` masked by a `CALayer` with
  `borderWidth = width`, `cornerRadius = resolvedCorner + width`, and
  `cornerCurve = .continuous` (matching macOS 27's native squircle corners
  with zero per-frame `CGPath` allocation; `CAShapeLayer` fallback is used
  only when `--border-cutouts` has non-empty holes).
  - **WindowServer + WindowManager.app z-ordering**: on macOS 27,
    `backingType = 5` windows without `tags = 1 << 32` float above all
    `WindowManager.app`-managed windows even after `SLSTransactionOrderWindow`.
    Tagging with `1 << 32` and pairing with SkyLight's `SLSWMBridgedWindow`
    (`initWithWindowID:`, `setWindowLevel:`, `orderWindow:relativeToID:relativeTo:orderGroup:`)
    alongside `SLSTransactionOrderWindow` honors exact relative ordering
    (directly above `target`, behind any window in front of `target`, and
    above attached sheets) completely off-main on `Border.queue` (**0.08 ms
    median, 0.1 ms max**, 0 ms on main vs 0.3–11 ms AppKit main-thread
    `order`). Still ordered in at alpha 0 when hidden (`closeslowcheck`).
  - **Same-frame move AND resize tracking (`BorderFollower`)**: WindowServer
    posts `806` (moved), `807` (resized), and `808` (reordered) immediately
    after mutating bounds and *before* compositing the next vsync frame,
    received on a dedicated connection (`cid2`) and `.userInteractive` runloop
    thread. Bounds reads use **`cid2`** (~20 µs median, 62 µs max — avoids
    `mainCid` 2.75 ms stalls). Moves (`806`) translate the single GPU border
    (~18 µs); resizes (`807`) atomically update `CALayer` frames +
    `SLSTransactionSetWindowShape` (MUST pass local `(0, 0, w, h)` origin +
    `SLSTransactionMoveWindowWithGroup` — screen-origin shapes drift!) via
    Apple's `CAFenceHandle` entanglement protocol (verified on 27.3.1):
    `+[CAFenceHandle newFenceFromDefaultServer]`, `addFence:` on BOTH
    `SLSTransactionGetFencingContext(txn)` AND the border's `caContext`,
    **`SLSTransactionCommitUsingMethod(txn, 4)` INSIDE the open
    `CATransaction` (before `CATransaction.commit()`)**, then
    `CATransaction.commit()` + `CATransaction.flush()` and `invalidate`
    (single CA commit carries layers + fences + `SLSTxn` payload; `method 4`
    avoids `conn->lastSLSCATransaction` so `SLSWindowIsOrderedIn` never stalls).
    `recutBorder()` skips `setHoles` while animating/dragging and `setHoles`
    is a no-op when cutouts are unchanged so stale frames never overwrite live
    resizes.
    Measured from a 3rd process across all 4 edges (`probes/phase3check.py`,
    `bench_phase3.py`): real mouse bottom-right drag **0.26 ms median,
    0.40 ms max**; top-left drag (origin+size) **0.29 ms median, 0.37 ms
    max**; animated tile resize **0.32 ms median**, **0 missed steps**,
    **0 hidden samples**, **0 `border-moved-before-window`**, **zero fade-out**.
    `--border-no-follow` turns following off (restoring fade-out).
    Reorders (`808`) re-order immediately on the event thread and trigger
    main `recutBorder()` to verify attached sheets.
    (`--border-cutouts` keeps the legacy level `normal+1` + `CAShapeLayer`
    cut-out path.)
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
- **WindowServer window events reach a normal AppKit app** (used by the
  border follower: moves, resizes and order of tiles; measured 2026-12-18 with
  test windows, SIP on):
  `SLSRegisterNotifyProc(proc, event, ctx)` after
  `SLSRequestNotificationsForWindows(cid, wids, n)` (asked again for new
  windows) delivers 806 moved, 807 resized, 808 reordered (a level change
  too), 815 ordered in, 816 ordered out, 804 closed, 811 window created,
  1507/1508 cursor hidden/shown (not front-app-changed), with the window id first in the data. Names for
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
- **A tile its app moves or resizes by itself** (Zoom widens its window,
  clamped to the screen at x=0, as its chat opens, and restores its old frame
  as it closes; seen 2026-12-19, 806/807 recorded from another process): the
  follower's connection takes 806/807 for every tiled window showing
  (`BorderFollower.watch`, refreshed at each layout), one callback per window
  at a time. With no mouse button down, no animation and no write of ours in
  the last second, the frame is read from the WindowServer (off main) once
  the WindowServer (off main) once it has been still for 40 ms and the tile
  put back (`putBackIfLeft`, also latching it into a hard-clipped Space
  when `clip_self_resizing = true`). If a self-resize arrives while the
  mouse button is still down (e.g. Zoom widening on `mouseDown` inside its
  chat list), it is queued in `pendingSelfCheck` instead of being dropped or
  misclassified as an edge-resize drag, and checked immediately on `mouseUp`.
  An app that fights our put-back unprompted (snapping back to the same
  off-tile size 3 times within 1.2 s with no user click/key in between) is
  left where it puts the window for 30 s (unclipped), the border around it
  there; user-triggered switches (e.g. clicking between Zoom chats every
  0.7–1.0 s) reset the counter so put-backs never pause during rapid chat
  switching. Before, nothing happened until the app's next rescan (18 s
  later in that case), the border left around the tile. The GPU border
  follows the resize live as it happens and lands with the put-back
  (`probes/selfresizecheck.py`).
  Zoom kept every frame written to it with Miter stopped (8 writes, either
  order, with and without the AXEnhancedUserInterface toggle).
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

## Displays: per-display & shared workspaces

Every display has its own independent 1–10 workspaces (`WorkspaceSet` per
display), its own native menu bar workspace list (`NSStatusItemDelegate`
replicants), and `Meta+Ctrl+Shift+1..0` sends a window directly to workspace
1–10 on the other display (`display = "next"`). Legacy `virtual_workspaces.mode`
and `multi_display = "group"|"underline"` keys are accepted silently for config
compatibility.

- Moving or swapping a workspace between displays uses `WorkspaceSet.exchange`
  of its tree, focus memory, and layout between two sets; `state.json` keeps
  its format. Unplugging a display reconciles each occupied workspace intact
  into the same index if free on `primary`, else the lowest empty workspace,
  and restores them cleanly on replug (`exiled`).
- **Native per-display menu bar items (`StatusBar.swift`)**: with 2+ displays
  and `settings.ui.menu_bar.multi_display = "per_display"` (the default;
  `"focused"` shows only the active display), Miter implements AppKit's private
  `NSStatusItemDelegate` (`createReplicantViewOfStatusItem:` /
  `statusItemContentViewsDidChange:`) on its single `NSStatusItem`, returning a
  real `NSStatusBarButton` inside each display's Apple-managed
  `NSStatusBarWindow` replicant (`_replicants`, keyed by each replicant's
  `_displayIdentifier` UUID). Zero custom overlay windows: Apple's own menu bar
  handles exact layout, height (`33 pt` notched vs `30 pt` external), vertical
  centering, vibrancy, dark/light adaptation, notch avoidance, Cmd-drag
  reordering, and fullscreen hiding while each display shows only its own
  workspaces and clicking switches that specific display.
- Focusing an empty display moves the pointer there and activates Finder; a
  hidden window taking focus then (Finder's) is ignored, so commands and new
  windows stay on that display. Clicking (or `focus_follows_mouse` onto) an
  empty display's desktop also shifts display focus there. Directional focus
  (`Meta+Left/Right/Up/Down`) crosses cleanly into empty displays and back out
  onto the edge-nearest window (including across mismatched monitor heights),
  and directional swap (`Meta+Shift+Left/Right/Up/Down`) moves a tile onto an
  empty adjacent display. `[settings] mouse_follows_focus` supports `false`,
  `"monitors"` (default: warps cursor to window center on cross-display keyboard
  focus), and `true`/`"always"`. New tiled windows (after the first 2 s) open
  on the display in use, wherever their app put them (`placeCreated` moves
  before sizing: verified across `XG32UCWMG` 100 Hz → `Built-in` 120 Hz that
  sizing before moving across heterogeneous monitors adds ~25 ms to Ghostty
  placement — `64–92 ms` vs `40–66 ms` — from double Metal/screen reconfiguration).
- `settle` unhides any `appHidden` apps whose windows transition to showing,
  activates a showing app before hiding outgoing ones, moves windows after any
  change between displays (newly hidden ones park at their new display's corner,
  floating ones keep their place relative to the display via `carry`), and only
  passes corner-parked windows to `checkParkedExposure`.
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
  (directory 0700, socket 0600, peer uid checked), paired with an exclusive
  `flock` instance lock (`miter.lock`) to prevent dual-daemon startup. Sandboxed apps can't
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
- No screen capture anywhere in Miter (privacy): zero `ScreenCaptureKit` linkage,
  zero Screen Recording permission calls or prompts. `ctl settings snapshot`
  renders only Miter's own window.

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
- Two displays: `displaycheck.py` needs exactly two, the second on the right.
  Every other test starts on the main display (`ctl display main`), and the
  harness puts every display back on the workspace it showed before handing back,
  and the window that was focused (`USER_SHOWING`: read from the user's own
  Miter as a run stops it, applied once it runs again; it used to come from the
  first test daemon, or nothing under suite.py, and the user was left on
  workspace 1): a plain `workspace 1` at clean-up acts on whichever display has
  focus, and with the user's window on the external display that was the
  external one. Tests that read "the workspace showing" take the main display's
  line of the dump, not the last.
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
