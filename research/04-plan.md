# Plan from here (2026-12-02) — all steps done; see git log

Each step is its own commit. The regression script (step 0) runs before and
after every step; a step isn't done until it passes.

0. **Daemon regression script** (`probes/regress.py` + `probes/wmtool`), using
   test windows closed by id and an independent observer: focus across apps and
   between two windows of one app; new-window placement (6 runs); workspace
   round trip; drag swap; quit restores parked windows.
1. **Cleanup, behaviour-neutral.** Keep comments that state a constraint; drop
   measurement history and narration. Remove dead code (ratio-based
   `Dwindle.resize`, the helper's selftest/dylib path, `snapdemo`,
   `smoothtest.py`). Swallow keys natively instead of spawning `/usr/bin/true`.
   Rewrite research docs and memory to the current truth (no screen capture;
   focus = AXMain + private make-key).
2. **Head-to-head benchmark vs rift** on a release build: t0 taken in the
   process that posts the key; animation off on both, animated reported
   separately; rift's launcher is osascript (labelled). Losses reported as-is.
3. **Packaging:** app bundle + `service` commands (installing the login item is
   the user's call, because rift's agent also runs at login); persist window →
   workspace across restarts; menu bar workspace indicator off the hot path;
   quiet logging by default; check whether the Accessibility grant survives
   rebuilds.
4. **Config keys still unbound:** stacks (read rift's stack code first), monitor
   focus / cross-display (untestable until a second display is connected).
5. **Omarchy extras:** active border, scratchpad, master-stack — bindings added
   commented out so no Cmd shortcut is taken without the user opting in.
6. **Loose ends:** reproduce the Music squeeze before building min-size
   handling; log if the mouse tap fails; Swift 6 strict concurrency last.

## Status
All six steps done (2026-12-02). Left for the user to decide: installing the
login item (`miter service install` from build/Miter.app, after removing
rift's), and a signing identity so rebuilds keep the Accessibility grant.
Open: second-display behaviour untested. (Minimum sizes: done 2026-12-02.)

## Follow-up (2026-12-03)
Done: recovery from AX glitches, floating-window navigation, layout (splits,
stacks, modes, minimums) across restarts, fullscreen back to the same tile,
two displays tested (probes/displaycheck.py). miter now runs as a signed
build/Miter.app; tests post input through it (probes/daemon.py).
Untested: a display dropping out and coming back; starting via launchd.
Known: only fullscreen entered with miter's key returns to its old tile
(the green button's window comes back as a new tile); starting miter while a
fullscreen Space is showing records that Space as home.

## Since (2026-12-03, later)
Renamed to Miter; login item dev.miter (launchd start verified). Workspace
rules, restricted `ctl exec`, floating windows kept in front (with no-raise
focus, Fable's same-app key-change route and a faster hop), border fades
during drags and is covered by floating windows, dialogs/file pickers managed
as floating, close/reopen fixes for apps that hide windows (Bear, Shapr3D),
a focus latency regression bisected and fixed (~13 ms), key delivery
measured (0.1 ms for posted keys; the old 14 ms note was wrong).
Still open: display unplug/return untested (probes/dropcheck.py, needs two
displays); green-button fullscreen returns as a new tile; apps slower than
5 s to show a normal window; same-app floating windows can't stay in front;
the benchmark measures only Miter (keys are posted through it).
