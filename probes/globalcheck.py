"""Two displays, workspaces shared across them (virtual_workspaces.mode = "global"):
each display shows a workspace of its own; a workspace key goes to the display that
has it; a free one opens on the display in use; windows and whole workspaces move
between displays; new windows open on the display in use; the menu bar groups the
workspaces by display; a display that goes away (simulated) and comes back; a restart.

Test windows only, on workspaces 7-10. The user's windows on display 1 are only
parked (display 1 switching to a test workspace) and shown again. Needs exactly two
displays, the second to the right of the first. Run under `caffeinate -di`.
"""
import os, re, subprocess, sys, tempfile, time

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
import daemon
BIN = daemon.BIN
TMP = tempfile.mkdtemp()
LOG = f"{TMP}/daemon.log"
daemon.build()

def ctl(*a): subprocess.run([BIN, "ctl", *map(str, a)], capture_output=True, timeout=5)
def wm(*a): return daemon.wmtool(*a)
def frames(): return {int(l.split()[0]): tuple(int(x) for x in l.split()[3:7]) for l in wm("list").splitlines()}
def displays(): return [tuple(int(x) for x in l.split()) for l in wm("displays").splitlines()]
def dump():
    ctl("dump"); time.sleep(0.3)
    return open(LOG).read().rsplit("focused:", 1)[-1]
def focused():
    m = re.match(r"\s*(\S+)", dump()); return None if not m or m[1] == "none" else int(m[1])
def inside(r, d, slack=2):
    return r is not None and r[0] >= d[0] - slack and r[1] >= d[1] - slack and r[0] + r[2] <= d[0] + d[2] + slack and r[1] + r[3] <= d[1] + d[3] + slack
def hidden(r):
    total = 0
    for d in displays():
        w = min(r[0] + r[2], d[0] + d[2]) - max(r[0], d[0]); h = min(r[1] + r[3], d[1] + d[3]) - max(r[1], d[1])
        total += max(0, w) * max(0, h)
    return total <= 34 * 2 + 1
def showing():
    """Display id → the workspace (1-based) it shows, from dump."""
    return {int(m[1]): int(m[2]) for m in re.finditer(r"(?m)^display (\d+) \(.*?\)\s+workspace (\d+)", dump())}
def ids_by_x():
    """Display ids, left to right (from dump's frames)."""
    found = re.findall(r"(?m)^display (\d+) \((-?\d+),", dump())
    return [int(i) for i, _ in sorted(found, key=lambda t: int(t[1]))]
def problems():
    line = [l for l in dump().splitlines() if l.startswith("workspaces:")]
    return line[-1] if line else "no workspaces line"
def where(w):
    """(display id, 1-based workspace, hidden) of window `w`, from dump."""
    disp = ws = None
    for l in dump().splitlines():
        m = re.match(r"display (\d+) \(.*?\)\s+workspace (\d+)", l)
        if m: disp, ws = int(m[1]), int(m[2]); continue
        m = re.match(r"\s+workspace (\d+) \(hidden\): (.*)", l)
        if m and disp and re.search(rf"\b{w}\b", m[2]): return (disp, int(m[1]), True)
        if disp and re.match(rf"\s+{w} ", l): return (disp, ws, False)
    return None
def menubar():
    ctl("dump"); time.sleep(0.3)
    return [l for l in open(LOG).read().splitlines() if l.startswith("menu bar:")][-1]
def wait(cond, secs=2.0):
    end = time.time() + secs
    while time.time() < end:
        v = cond()
        if v: return v
        time.sleep(0.1)
    return cond()

results = []
def check(name, ok, detail=""):
    results.append((name, bool(ok)))
    print(f"  {'PASS' if ok else 'FAIL'}  {name}  {detail}", flush=True)

ds = displays()
if len(ds) != 2: sys.exit(f"needs exactly two displays, found {ds}")
d1, d2 = sorted(ds)
user_before = frames()
users = [w for w in user_before if not hidden(user_before[w]) and inside(user_before[w], d1)]   # showing on display 1

GLOBAL = {("virtual_workspaces", "mode"): '"global"'}
daemon.stop()
assert daemon.start(LOG, workspace=None, sections=GLOBAL), "daemon didn't start"
helpers = []
def helper(n, at, tag, extra=()):
    cmd, log = f"{TMP}/{tag}.cmd", f"{TMP}/{tag}.log"
    open(cmd, "w").close()
    subprocess.Popen([f"{HERE}/helper", str(n), cmd, "--at", f"{at[0]},{at[1]}", *extra], stdout=open(log, "w"), stderr=subprocess.STDOUT)
    helpers.append(cmd)
    wait(lambda: "READY" in open(log).read(), 5)
    ids = [int(x) for x in re.findall(r"WIN idx=\d+ wid=(\d+)", open(log).read())]
    wait(lambda: all(re.search(rf"\+ window {w} ", open(LOG).read()) for w in ids), 5)
    return ids

ids = []
try:
    ctl("ffm", "off")
    time.sleep(2.2)                        # new windows follow the display in use only after start-up
    one, two = ids_by_x()
    s = showing()
    check("each display shows a workspace of its own", s.get(one) != s.get(two), f"{s}")
    check("no workspace on two displays", problems() == "workspaces: shared across displays", problems())
    check("menu bar groups workspaces by display", "⏐" in menubar(), menubar())

    # Display 2 on an empty test workspace first (the user may have windows showing there).
    ctl("display", "right"); time.sleep(0.5)
    ctl("workspace", 7); time.sleep(0.6)
    ctl("display", "left"); time.sleep(0.4)
    # A free workspace opens on the display in use.
    ctl("display", "right"); time.sleep(0.5)
    check("focus an empty display: nothing focused there", focused() is None and showing().get(two) == 7, f"{focused()} {showing()}")
    ctl("workspace", 8); time.sleep(0.6)
    check("free workspace 8 opens on display 2", showing().get(two) == 8, f"{showing()}")
    check("display 1 unaffected", all(frames().get(w) == user_before[w] for w in users))

    # A new window opens on the display in use, wherever its app put it.
    (a,) = helper(1, (d1[0] + 100, d1[1] + 150), "ha"); ids.append(a)
    time.sleep(0.8)
    check("new window A (opened on display 1) tiles on display 2", inside(frames()[a], d2), f"{frames()[a]}")

    # A workspace key goes to the display that has it.
    ctl("display", "left"); time.sleep(0.5)
    ctl("workspace", 8); time.sleep(0.6)
    check("workspace 8 from display 1: focus goes to A on display 2", focused() == a, f"{focused()}")
    check("...display 1 still shows its own", showing().get(one) == s.get(one) and all(frames().get(w) == user_before[w] for w in users),
          f"{showing()}")

    # Display 1 to free workspace 9 (the user's windows park); window B opens there.
    ctl("display", "left"); time.sleep(0.4)
    ctl("workspace", 9); time.sleep(0.6)
    check("workspace 9 opens on display 1", showing().get(one) == 9, f"{showing()}")
    (b,) = helper(1, (d1[0] + 100, d1[1] + 150), "hb"); ids.append(b)
    time.sleep(0.8)
    check("window B tiles on display 1", inside(frames()[b], d1), f"{frames()[b]}")

    # Window to the display on the right: joins workspace 8 there.
    ctl("focus", b); time.sleep(0.3)
    ctl("todisplay", "right"); time.sleep(0.8)
    fr = frames()
    check("move window right: B on display 2 with A", inside(fr[b], d2) and inside(fr[a], d2) and focused() == b,
          f"A {fr[a]} B {fr[b]} focused {focused()}")

    # Move to a free workspace: it's on the window's display; then to 9, showing on display 1.
    ctl("move", 10); time.sleep(0.8)
    check("move B to free workspace 10: shows on display 2, B with it", showing().get(two) == 10 and inside(frames()[b], d2),
          f"{showing()} B {frames()[b]}")
    ctl("move", 9); time.sleep(0.8)
    check("move B to workspace 9 (showing on display 1): B there, followed", inside(frames()[b], d1) and focused() == b,
          f"B {frames()[b]} focused {focused()}")

    # The whole workspace to the right; display 1 goes back to the user's.
    ctl("wsdisplay", "right"); time.sleep(1.0)
    fr = frames()
    check("move workspace 9 right: shows on display 2 with B", showing().get(two) == 9 and inside(fr[b], d2), f"{showing()} B {fr[b]}")
    check("...display 1 back to the user's workspace",
          (showing().get(one) == s.get(one) if users else showing().get(one) != 9)
          and wait(lambda: all(frames().get(w) == user_before[w] for w in users), 3), f"{showing()}")
    check("...A hidden with workspace 8, on display 2", hidden(fr[a]), f"A {fr[a]}")
    check("still no workspace on two displays", problems() == "workspaces: shared across displays", problems())
    m = menubar()
    groups = re.search(r'"(.*)"', m)[1].split("⏐")
    check("menu bar: 8 and 9 in display 2's group", len(groups) == 2 and {"8", "9"} <= set(groups[1].split()), m)

    # Floating window: keeps its place relative to the display it moves to. Display 1 shows
    # free workspace 10 first, so A never tiles among the user's windows.
    ctl("display", "left"); time.sleep(0.4)
    ctl("workspace", 10); time.sleep(0.6)
    ctl("workspace", 8); time.sleep(0.6)

    # Dual-display edge crossing: directional focus crosses into an empty display (and never jumps the
    # wrong way from it), swap moves a window into an empty display, and mouse_follows_focus warps
    # the cursor across monitors.
    ctl("mff", "monitors"); time.sleep(0.2)
    ctl("focus", a); time.sleep(0.3)
    ctl("focus", "left"); time.sleep(0.5)
    check("focus left into empty display 1 focuses display 1", focused() is None, f"focused {focused()}")
    ctl("focus", "left"); time.sleep(0.4)
    check("focus left from leftmost empty display stays put", focused() is None, f"focused {focused()}")
    ctl("focus", "right"); time.sleep(0.5)
    import ctypes
    class _CGPoint(ctypes.Structure): _fields_ = [("x", ctypes.c_double), ("y", ctypes.c_double)]
    _cg = ctypes.CDLL("/System/Library/Frameworks/CoreGraphics.framework/CoreGraphics")
    _cg.CGEventCreate.restype = ctypes.c_void_p
    _cg.CGEventCreate.argtypes = [ctypes.c_void_p]
    _cg.CGEventGetLocation.restype = _CGPoint
    _cg.CGEventGetLocation.argtypes = [ctypes.c_void_p]
    _cg.CFRelease.argtypes = [ctypes.c_void_p]
    _ev = _cg.CGEventCreate(None)
    pt = _cg.CGEventGetLocation(_ev)
    _cg.CFRelease(_ev)
    fa_now = frames()[a]
    check("focus right from empty display 1 lands on A with cursor warped to display 2",
          focused() == a and inside((pt.x, pt.y, 1, 1), fa_now, slack=20),
          f"focused {focused()} cursor ({int(pt.x)},{int(pt.y)}) A {fa_now}")
    ctl("swap", "left"); time.sleep(0.8)
    check("swap left into empty display 1 moves A there", inside(frames()[a], d1) and focused() == a,
          f"A {frames()[a]} focused {focused()}")
    ctl("swap", "right"); time.sleep(0.8)
    check("swap right into empty display 2 moves A back", inside(frames()[a], d2) and focused() == a,
          f"A {frames()[a]} focused {focused()}")
    ctl("swapws", "left"); time.sleep(0.9)
    check("swapws left in global swaps workspace 8 (A) ↔ workspace 10 across displays",
          showing().get(one) == 8 and showing().get(two) == 10 and inside(frames()[a], d1),
          f"{showing()} A {frames()[a]}")
    ctl("swapws", "right"); time.sleep(0.9)
    check("swapws right swaps back",
          showing().get(two) == 8 and showing().get(one) == 10 and inside(frames()[a], d2),
          f"{showing()} A {frames()[a]}")
    ctl("mff", "off"); time.sleep(0.2)

    ctl("focus", a); ctl("float"); time.sleep(0.8)
    fa = frames()[a]
    ctl("todisplay", "left"); time.sleep(0.9)
    fb = frames()[a]
    rel = lambda r, d: ((r[0] + r[2] / 2 - d[0]) / d[2], (r[1] + r[3] / 2 - d[1]) / d[3])
    check("floating A moved left: on display 1, same relative place", inside(fb, d1)
          and all(abs(x - y) < 0.12 for x, y in zip(rel(fa, d2), rel(fb, d1))), f"before {fa} after {fb}")
    ctl("float"); time.sleep(0.6)           # tiled again, alone on display 1's workspace 10
    ctl("todisplay", "right"); time.sleep(0.8)
    check("A back to display 2", inside(frames()[a], d2), f"{frames()[a]}")
    ctl("display", "left"); time.sleep(0.4)
    ctl("workspace", s.get(one)); time.sleep(0.6)
    check("display 1 back to the user's workspace", wait(lambda: all(frames().get(w) == user_before[w] for w in users), 3))

    # Display 2 goes away (simulated: it's still there, Miter takes it as gone) and comes back.
    ctl("workspace", 9); time.sleep(0.4)       # ensure display 2's previous is 9 (B) before showing 8 (A)
    ctl("workspace", 8); time.sleep(0.5)       # display 2 shows 8 (A); 9 (B) is hidden there
    ctl("simulate-display-off", two); time.sleep(3.5)
    wa, wb = where(a), where(b)
    check("display 2 gone: A and B on display 1, hidden, numbers kept",
          wa == (one, 8, True) and wb == (one, 9, True) and two not in showing(), f"A {wa} B {wb} {showing()}")
    ctl("workspace", 8); time.sleep(0.6)
    check("workspace 8 now shows on display 1", where(a) == (one, 8, False) and inside(frames()[a], d1), f"{where(a)} {frames()[a]}")
    ctl("simulate-display-on", two); time.sleep(3.5)
    fr = frames()
    check("display 2 back: workspace 8 (showing on display 1) stays there", inside(fr[a], d1), f"A {fr[a]}")
    check("...workspace 9 goes back and shows on display 2", showing().get(two) == 9 and inside(fr[b], d2), f"{showing()} B {fr[b]}")
    check("...no workspace on two displays", problems() == "workspaces: shared across displays", problems())

    # A restart keeps where each workspace is.
    before = showing()
    daemon.stop()
    assert daemon.start(LOG, workspace=None, sections=GLOBAL), "daemon didn't restart"
    time.sleep(2.0)
    fr = frames()
    check("restart: same workspaces showing, A and B in place", showing() == before and inside(fr[a], d1) and inside(fr[b], d2),
          f"{before} → {showing()} A {fr[a]} B {fr[b]}")

    # Upgrading from workspaces per display: both displays have a workspace 8.
    for w in (a, b): ctl("close", w)
    time.sleep(0.8)
    daemon.stop()
    assert daemon.start(LOG, workspace=None, sections={("virtual_workspaces", "mode"): '"per_display"'}), "per-display daemon didn't start"
    time.sleep(1.0)
    ctl("ffm", "off")
    ctl("display", "main"); time.sleep(0.3); ctl("workspace", 8); time.sleep(0.6)
    (p1,) = helper(1, (d1[0] + 100, d1[1] + 150), "p1"); ids.append(p1)
    ctl("display", 1); time.sleep(0.3); ctl("workspace", 8); time.sleep(0.6)
    p2, p3 = helper(2, (d2[0] + 100, d2[1] + 150), "p2"); ids += [p2, p3]
    time.sleep(0.8)
    ctl("focus", p3); time.sleep(0.3); ctl("float"); time.sleep(0.8)
    fr = frames()
    check("setup, per display: a workspace 8 on each display, display 2's with a floating window",
          where(p1) == (one, 8, False) and where(p2) == (two, 8, False) and inside(fr[p3], d2), f"{where(p1)} {where(p2)} P3 {fr.get(p3)}")
    daemon.stop()
    assert daemon.start(LOG, workspace=None, sections=GLOBAL), "daemon didn't restart"
    time.sleep(2.0)
    w1, w2, fr, k = where(p1), where(p2), frames(), showing().get(two)
    check("shared: display 1 keeps 8; display 2's becomes a free number, its tile and floating window with it",
          w1 == (one, 8, False) and k not in (None, 8) and w2 == (two, k, False) and inside(fr[p3], d2) and not hidden(fr[p3]),
          f"P1 {w1} P2 {w2} showing {showing()} P3 {fr.get(p3)}")
    mark = len(open(LOG).read())
    daemon.stop()
    assert daemon.start(LOG, workspace=None, sections=GLOBAL), "daemon didn't restart"
    time.sleep(2.0)
    fr = frames()
    check("...and the next start keeps that numbering", showing().get(two) == k and where(p2) == (two, k, False)
          and inside(fr[p3], d2) and not hidden(fr[p3]) and " is now " not in open(LOG).read()[mark:],
          f"showing {showing()} P2 {where(p2)} P3 {fr.get(p3)}")
    ctl("ffm", "off")
finally:
    for w in ids: ctl("close", w)
    time.sleep(0.8)
    for cmd in helpers: open(cmd, "a").write("stop\n")
    time.sleep(0.8)
    if "two" in globals():
        ctl("simulate-display-on", two); time.sleep(0.5)
        started = globals().get("s") or {}
        if started.get(two):                 # display 2 back on the workspace it started with
            ctl("display", 1); time.sleep(0.3); ctl("workspace", started[two]); time.sleep(0.6)
    ctl("display", "main"); time.sleep(0.3)
    ctl("workspace", (globals().get("s") or {}).get(globals().get("one"), 1)); time.sleep(0.6)
    ctl("ffm", "on")
    daemon.restore_user_daemon()
    # Showing ones exactly where they were; hidden ones still hidden (when user daemon is running).
    back = lambda: all(frames().get(w) == user_before[w] if not hidden(user_before[w])
                       else (daemon.SUITE or hidden(frames()[w]))
                       for w in user_before if w in frames())
    check("user's windows back where they were", wait(back, 4), str({w: frames().get(w) for w in user_before}))

failed = [n for n, ok in results if not ok]
print(f"\n{len(results) - len(failed)}/{len(results)} passed" + (f"; FAILED: {failed}" if failed else ""))
print(f"daemon log: {LOG}")
sys.exit(1 if failed else 0)
