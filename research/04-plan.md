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
login item (`macwm service install` from build/macwm.app, after removing
rift's), and a signing identity so rebuilds keep the Accessibility grant.
Open: minimum-size-aware layout (apps that can't shrink overflow their tile);
second-display behaviour untested.
Known bug: a window put into native fullscreen (the `fullscreen` action) drops
out of management (discovery skips AXFullScreen windows), so the same key
can't take it back out; it has to be done from the app.
