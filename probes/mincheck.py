#!/usr/bin/env python3
"""Windows that won't take their tile's size: minimums are learned at once, remembered
per app, checked before they're trusted, and unlearned when they go; minimums that don't
fit overlap on screen; the border goes around the window's real frame and never over a
window in front. Test windows only, on workspaces 8-10.

    caffeinate -di python3 probes/mincheck.py
"""
import os, re, shutil, subprocess, sys, tempfile, time

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
PROBES = f"{ROOT}/probes"
sys.path.insert(0, PROBES)
import daemon
MITER = daemon.BIN
TMP = tempfile.mkdtemp(prefix="miter-min-")
W1, W2, W3 = 8, 9, 10
APP = "HelperApp.app/Contents/MacOS/helperapp"     # the helper with a bundle id
HELPERS = []
LOG = f"{TMP}/miter.log"
results = []

def run(*a, **kw): return subprocess.run(list(map(str, a)), capture_output=True, text=True, **kw).stdout
def ctl(*a): return run(MITER, "ctl", *a)
def wm(*a): return daemon.wmtool(*a)
def log(): return open(LOG).read() if os.path.exists(LOG) else ""

def wait(pred, timeout=3.0, step=0.05):
    end = time.time() + timeout
    while time.time() < end:
        v = pred()
        if v: return v
        time.sleep(step)
    return pred()

def check(name, ok, detail=""):
    results.append((name, bool(ok)))
    print(f"  {'PASS' if ok else 'FAIL'}  {name}" + (f"  ({detail})" if detail else ""), flush=True)

def order():
    """On-screen windows front to back, with their frames (Miter's own left out)."""
    out = []
    for line in wm("list").splitlines():
        wid, pid, owner, x, y, w, h = line.split()
        if owner.lower() != "miter": out.append((int(wid), (int(x), int(y), int(w), int(h))))
    return out
def frames(): return dict(order())

def helper(count, name, extra=(), binary="helper"):
    cmdfile, logfile = f"{TMP}/{name}.cmd", f"{TMP}/{name}.log"
    open(cmdfile, "w").close()
    HELPERS.append((cmdfile, logfile))
    subprocess.Popen(f"nohup '{PROBES}/{binary}' {count} '{cmdfile}' {' '.join(extra)} > '{logfile}' 2>&1 &", shell=True)
    wait(lambda: "READY" in open(logfile).read() if os.path.exists(logfile) else False, 5)
    wids = [int(w) for w in re.findall(r"WIN idx=\d+ wid=(\d+)", open(logfile).read())]
    wait(lambda: all(re.search(rf"\+ window {w} ", log()) for w in wids), 5)
    return cmdfile, wids

def stamp(pattern, text=None):
    """Uptime (ms) of the first log line matching `pattern`."""
    m = re.search(rf"(?m)^\[([0-9.]+)\] .*{pattern}", text if text is not None else log())
    return float(m[1]) if m else None

def overlap(a, b):
    w = min(a[0] + a[2], b[0] + b[2]) - max(a[0], b[0])
    h = min(a[1] + a[3], b[1] + b[3]) - max(a[1], b[1])
    return max(0, w) * max(0, h)

def border_check():
    """(px the border is off the focused window's real frame, ring samples over windows in front
    or under windows behind, samples in all, where it is in the window order)."""
    b = daemon.border_check()
    return (b["off"], b["over"] + b["under"], b["samples"], b["place"]) if b else None

def border_ok(wid):
    """Focus `wid`; the border must sit on its real frame, directly above it in the window order
    (read by this process), with nothing of the ring over or under another window."""
    ctl("focus", wid)
    return wait(lambda: daemon.border_right(wid), 2), border_check()

def focused():
    m = re.search(r"focused: (\d+)", ctl("dump"))
    return int(m[1]) if m else None

def border_moves(switch):
    """The frames the border window takes (as another process sees them) while `switch` runs."""
    probe = f"{PROBES}/slsprobe"
    if not os.path.exists(probe): return None
    owned = run(f"{PROBES}/wmtool", "owned", daemon.running().split()[0])
    borders = [l.split()[0] for l in owned.splitlines() if len(l.split()) > 1 and l.split()[1] == "0"]
    if not borders: return None
    watch = subprocess.Popen([probe, "watch", "900", *borders], stdout=subprocess.PIPE, text=True)
    time.sleep(0.15)
    switch()
    out, _ = watch.communicate()
    seen = []
    for g in re.findall(r"CHG t=\d+ wid=\d+ (.*)", out):
        if not seen or seen[-1] != g: seen.append(g)
    return seen

def close(wids, *cmdfiles):
    for w in wids: ctl("close", w)
    time.sleep(0.5)
    for c in cmdfiles: open(c, "a").write("stop\n")
    time.sleep(0.4)

def main():
    daemon.require_session()
    daemon.build()
    subprocess.run(["make", "-s", "-C", PROBES, "helperapp"], check=True)
    dx, dy, dw, dh = map(int, wm("displays").split()[:4])
    half = dw // 2
    big = half + 180                      # a minimum wider than half the display
    daemon.stop()
    assert daemon.start(LOG, workspace=None), "daemon didn't start"
    ctl("ffm", "off")
    ctl("workspace", W1); time.sleep(0.5)
    # A window that's open before a test daemon starts, of a program that isn't one of the
    # tests' (a copy of the helper elsewhere), stands in for the user's own: opened on this
    # workspace, then the daemon is restarted.
    shutil.copy(f"{PROBES}/helper", f"{TMP}/bystander")
    pcmd, plog = f"{TMP}/bystander.cmd", f"{TMP}/bystander.log"
    open(pcmd, "w").close(); HELPERS.append((pcmd, plog))
    subprocess.Popen(f"nohup '{TMP}/bystander' 1 '{pcmd}' > '{plog}' 2>&1 &", shell=True)
    wait(lambda: os.path.exists(plog) and "READY" in open(plog).read(), 5)
    bystander = int(re.search(r"WIN idx=0 wid=(\d+)", open(plog).read())[1])
    wait(lambda: re.search(rf"\+ window {bystander} ", log()), 5); time.sleep(0.5)
    daemon.stop()
    mark = len(log())
    assert daemon.start(LOG, workspace=None), "daemon didn't start again"
    ctl("ffm", "off")
    wait(lambda: re.search(rf"\+ window {bystander} ", log()[mark:]), 5)
    reply = ctl("close", bystander); time.sleep(0.8)
    there = str(bystander) in run(f"{PROBES}/wmtool", "owned", re.search(r"READY pid=(\d+)", open(plog).read())[1])
    check("a test daemon won't close a window that was open before it started (a cleanup once closed the user's terminal)",
          "refused" in reply and there, reply.strip())
    open(pcmd, "a").write("stop\n"); time.sleep(0.6)
    ctl("workspace", W1); time.sleep(0.5)
    ctl("layout", "dwindle")
    # A minimum an earlier, failed run left for the test app is dropped when asked (as in 3).
    c0, (z1,) = helper(1, "flush-a")
    c00, (z2,) = helper(1, "flush-b", binary=APP)
    time.sleep(0.8)
    tilew = frames()[z1][2]               # a half-display tile's width
    tileh = frames()[z1][3]
    # A cell size that rounds such a tile up by 4-20 px (Miter takes up to 24 px over for
    # rounding): fixed at 37 it depended on the display's width (852 px tiles: 36 px over).
    snap = next(n for n in range(30, 80) if 4 <= -tilew % n <= 20 and -tileh % n <= 20)
    close([z1, z2], c0, c00)

    # 1. A window that won't shrink to its tile: learned at once, and nothing overlaps.
    c1, (a,) = helper(1, "plain")
    mark = len(log())
    c2, (m,) = helper(1, "min", ["--min", f"{big}x400"], binary=APP)
    def settled():
        f = frames()
        return a in f and m in f and f[m][2] >= big and overlap(f[a], f[m]) == 0
    ok = wait(settled, 3)
    new = log()[mark:]
    placed, learned = stamp(rf"\+ window {m} ", new), stamp(rf"{m} \S+ won't go below", new)
    took = learned - placed if placed and learned else None
    check("a minimum is learned and laid out around", ok, f"{ {w: frames().get(w) for w in (a, m)} }")
    check("…within 150 ms of the window appearing (was 450+)", took is not None and took < 150, f"{took and round(took)} ms")
    good, b = border_ok(m)
    check("border on the window's real frame, none of it over a window in front", good, f"{b}")
    # For the record: nothing among a window's AX attributes tells its minimum.
    pid = re.search(r"READY pid=(\d+)", open(f"{TMP}/min.log").read())[1]
    print("  AX attributes of the window with a minimum:", wm("axattrs", pid).strip(), flush=True)

    # 2. The app's next window starts from that minimum: right the first time, and checked.
    mark = len(log())
    c3, (m2,) = helper(1, "min2", ["--min", f"{big}x400"], binary=APP)
    time.sleep(1.0)
    new = log()[mark:]
    f = frames()
    check("the app's next window isn't laid out twice (no minimum to learn)",
          not re.search(rf"{m2} \S+ won't go below", new) and not re.search(rf"{m2} \S+ goes below", new), "")
    check("…and has the room it needs", m2 in f and f[m2][2] >= big, f"{f.get(m2)}")
    close([m2], c3)

    # 3. …but a window of that app without the minimum gives it up when asked
    # (beside one other window, where the supposed minimum would shape the layout).
    ctl("workspace", W2); time.sleep(0.5)
    ctl("layout", "dwindle")
    c8, (o,) = helper(1, "other")
    mark = len(log())
    c4, (n,) = helper(1, "nomin", binary=APP)
    ok = wait(lambda: re.search(rf"{n} \S+ goes below", log()[mark:]), 3)
    time.sleep(0.6)
    f = frames()
    check("a supposed minimum is dropped when the window takes less", ok and n in f and f[n][2] < big - 100, f"{f.get(n)}")
    close([n, o], c4, c8)
    ctl("workspace", W1); time.sleep(0.5)

    # 4. A resize held by a minimum says so; once the minimum is gone, the same key works.
    ctl("focus", a); time.sleep(0.2)
    before = frames()[a][2]
    out = ctl("resize", 400, "width", a)
    time.sleep(0.5)
    check("a resize into a minimum is reported as held", "held" in out and abs(frames()[a][2] - before) <= 4, out.strip())
    open(c2, "a").write("min 0 300 300\n"); time.sleep(1.2)     # a window is asked at most once a second
    mark = len(log())
    ctl("resize", 100, "width", a)
    ok = wait(lambda: frames()[a][2] >= before + 90, 3)
    check("with the minimum gone, the held resize goes through", ok,
          f"{before} → {frames()[a][2]}; {'unlearned' if re.search(rf'{m} .* goes below', log()[mark:]) else 'not unlearned'}")
    close([a, m], c1, c2)

    # 5. Minimums that don't fit: both keep their size, on screen, overlapping; focus raises.
    ctl("workspace", W2); time.sleep(0.5)
    ctl("layout", "dwindle")
    c5, (p, q) = helper(2, "two", ["--min", f"{big}x400", "--min-all"])
    def both():
        f = frames()
        return p in f and q in f and all(f[w][2] >= big and f[w][0] >= dx and f[w][0] + f[w][2] <= dx + dw for w in (p, q))
    ok = wait(both, 4)
    f = frames()
    check("minimums that don't fit: each keeps its size, on screen", ok, f"{f.get(p)} {f.get(q)}")
    check("…overlapping rather than squeezed", p in f and q in f and overlap(f[p], f[q]) > 0, "")
    for w in (p, q):
        good, b = border_ok(w)
        front = [x for x, _ in order() if x in (p, q)]
        check(f"…focus raises {'the first' if w == p else 'the second'}, its border whole and on its frame",
              good and front and front[0] == w, f"{b}, front {front[:1]}")
    # The other tile comes in front with no focus change: it is cut out of the border.
    ctl("focus", p); time.sleep(0.5)
    open(c5, "a").write("front 1\n")
    def cut():
        front = [x for x, _ in order() if x in (p, q)]
        b = border_check()
        return front[:1] == [q] and focused() == p and b and b[1] == 0 and b[2] > 0 and daemon.border_right(p)
    ok = wait(cut, 2.5, 0.1)
    front = [x for x, _ in order() if x in (p, q)]
    check("…a tile raised over the focused one is in front of its border", ok,
          f"{border_check()}, front {front[:1]}, focused {focused()}; {re.search(r'border: .*', ctl('dump'))[0][:120]}")
    # Keyboard: each is reached from the other, and they swap.
    left, right = sorted((p, q), key=lambda w: frames()[w][0])
    ctl("focus", left); time.sleep(0.3)
    ctl("focus", "right"); ok_r = wait(lambda: focused() == right, 1.5)
    ctl("focus", "left"); ok_l = wait(lambda: focused() == left, 1.5)
    check("…focus left/right reaches each from the other", ok_r and ok_l, f"right {bool(ok_r)}, left {bool(ok_l)}")
    ctl("swap", "right")
    ok = wait(lambda: frames()[left][0] > frames()[right][0], 2)
    check("…and swap exchanges them", ok, f"{frames().get(left)} {frames().get(right)}")
    close([p, q], c5)

    # 6. A window that rounds its size up (a terminal's cells) isn't taken for a minimum.
    ctl("workspace", W3); time.sleep(0.5)
    ctl("layout", "dwindle")
    c6, (s1, s2) = helper(2, "snap", ["--snap", str(snap)])
    time.sleep(1.2)
    check("a size rounded up by the app isn't learned as a minimum", not re.search(rf"({s1}|{s2}) \S+ won't go below", log()), "")
    good, b = border_ok(s1)
    real, tile = frames().get(s1), re.search(rf"(?m)^\s+{s1} \S+ \((-?\d+),(-?\d+) (\d+)x(\d+)\)", ctl("dump"))
    check("…and the border follows its real frame, not its tile", good, f"{b}; real {real}, tile {tile and tile.groups()}")
    # Coming back to this workspace, the border goes straight to that frame (not the tile first).
    ctl("workspace", W2); time.sleep(0.7)
    moves = border_moves(lambda: ctl("workspace", W3))
    time.sleep(0.4)
    b = border_check()
    if moves is not None:
        check("…at once after a workspace switch (one border frame, not two)", len(moves) <= 1 and b and b[0] <= 1, f"{moves}, {b}")
    close([s1, s2], c6)

    # 6b. …while a real minimum only a few pixels over its tile is learned (it used to be ignored).
    c9, (k1,) = helper(1, "plain2")
    c10, (k2,) = helper(1, "slight", ["--min", f"{tilew + 12}x300"])
    def slight():
        f = frames()
        return k1 in f and k2 in f and f[k2][2] >= tilew + 12 and overlap(f[k1], f[k2]) == 0
    ok = wait(slight, 3)
    check("a minimum 12 px over its tile is learned, with no overlap left", ok and re.search(rf"{k2} \S+ won't go below", log()),
          f"{frames().get(k1)} {frames().get(k2)}")
    close([k1, k2], c9, c10)

    # 7. A window that won't grow to its tile: the border is around the window.
    c7, (x1,) = helper(1, "max", ["--max", "700x500"])
    time.sleep(1.0)
    good, b = border_ok(x1)
    real = frames().get(x1)
    check("a window smaller than its tile has the border around itself", good and real and real[2] <= 700, f"{b}; real {real}")
    close([x1], c7)

    # 7b. A minimum first met at the end of an animated resize (the neighbour grows into it).
    c21, (g1,) = helper(1, "plain7")
    c22, (g2,) = helper(1, "midmin", ["--min", f"{tilew - 100}x400"])
    time.sleep(1.0)
    before = len(re.findall(rf"{g2} \S+ won't go below", log()))
    mark = len(log())
    ctl("resize", 300, "width", g1)
    ok = wait(lambda: re.search(rf"{g2} \S+ won't go below", log()[mark:]), 3)
    time.sleep(0.8)
    f = frames()
    good, b = border_ok(g2)
    check("a minimum met at the end of an animated resize is learned",
          before == 0 and ok and overlap(f[g1], f[g2]) == 0 and f[g2][0] + f[g2][2] <= dx + dw and good,
          f"{f.get(g1)} {f.get(g2)}, border {b}, learned before {before}")
    close([g1, g2], c21, c22)

    # 7c. A tile that leaves its place by itself (an app restoring its own frame as it
    # launches, like Shapr3D) is put back at the next look at the app.
    c23, (r1,) = helper(1, "plain8")
    c24, (r2,) = helper(1, "stray")
    time.sleep(1.2)
    tile = frames()[r2]
    mark = len(log())
    open(c24, "a").write("move 0 300 300\n")
    ok = wait(lambda: re.search(rf"{r2} helper left its tile", log()[mark:]), 5)
    time.sleep(0.5)
    check("a tile that moved itself is put back", ok and frames()[r2] == tile, f"{frames().get(r2)}, tile {tile}")
    close([r1, r2], c23, c24)

    # 8. Apps that apply a size late (the move at once, the size 120 ms after).
    # 8a. With a real minimum: still learned, by the slower check.
    c11, (l1,) = helper(1, "plain3")
    c12, (l2,) = helper(1, "latemin", ["--min", f"{big}x400", "--late-resize", "120"])
    def late_ok():
        f = frames()
        return (l1 in f and l2 in f and f[l2][2] >= big and overlap(f[l1], f[l2]) == 0
                and all(f[w][0] >= dx and f[w][0] + f[w][2] <= dx + dw for w in (l1, l2)))
    check("a late-resizing app's minimum is still learned", wait(late_ok, 4) and re.search(rf"{l2} \S+ won't go below", log()),
          f"{frames().get(l1)} {frames().get(l2)}")
    close([l1, l2], c11, c12)
    # 8b. Without one, shrinking from a bigger size: not taken for a minimum.
    c13, (l3,) = helper(1, "late", ["--late-resize", "120"])
    time.sleep(1.0)
    c14, (l4,) = helper(1, "plain4")
    time.sleep(2.5)
    f = frames()
    check("a late-resizing app's old size isn't taken for a minimum",
          not re.search(rf"{l3} \S+ won't go below", log()) and l3 in f and f[l3][2] <= tilew + 4 and overlap(f[l3], f[l4]) == 0,
          f"{f.get(l3)} {f.get(l4)}")
    close([l3, l4], c13, c14)
    # 8c. Late and rounding up: not a minimum either, and the border finds its frame.
    c15, (l5, l6) = helper(2, "latesnap", ["--snap", str(snap), "--late-resize", "120"])
    time.sleep(2.0)
    good, b = border_ok(l5)
    check("a late-resizing app that rounds sizes up: no minimum, border on its frame",
          good and not re.search(rf"({l5}|{l6}) \S+ won't go below", log()), f"{b}; {frames().get(l5)}")
    close([l5, l6], c15)
    # 8d. Its app's supposed minimum is dropped although the answer comes late.
    c16, (o2,) = helper(1, "plain5")
    c17, (m3,) = helper(1, "min3", ["--min", f"{big}x400"], binary=APP)
    wait(lambda: re.search(rf"{m3} \S+ won't go below", log()), 3)
    close([m3], c17)
    mark = len(log())
    c18, (n2,) = helper(1, "latenomin", ["--late-resize", "120"], binary=APP)
    ok = wait(lambda: re.search(rf"{n2} \S+ goes below", log()[mark:]), 3)
    time.sleep(0.8)
    f = frames()
    check("a late-resizing window drops its app's supposed minimum", ok and n2 in f and f[n2][2] < big - 100, f"{f.get(n2)}")
    close([n2, o2], c18, c16)

    # 9. A held resize key (ten presses in a row) asks a slow app once, not ten times.
    c19, (a2,) = helper(1, "plain6")
    c20, (m4,) = helper(1, "slowmin", ["--min", f"{big}x400", "--slow-resize", "100"])
    wait(lambda: re.search(rf"{m4} \S+ won't go below", log()), 4)
    time.sleep(2.5)                       # past the check a second after learning
    mark = len(log())
    t0 = time.time()
    outs = [ctl("resize", 50, "width", a2) for _ in range(10)]
    burst = time.time() - t0
    time.sleep(0.6)
    asks = len(re.findall(rf"asking {m4} ", log()[mark:]))
    check("ten held resizes ask the slow app once", asks == 1 and all("held" in o for o in outs), f"{asks} question(s) in {burst:.2f} s")
    close([a2, m4], c19, c20)

    # 9. A minimum the app gives the WindowServer before the window shows (as a nib's): laid out
    #    around from the start, nothing to learn (SLSWindowIteratorGetConstraints).
    ctl("workspace", W2); time.sleep(0.5)
    c31, (pp1,) = helper(1, "pubplain")
    mark = len(log())
    # Made at its minimum, as apps make windows: macOS publishes the smaller of the minimum and the
    # window's size (one made smaller than its minimum gives its own size: a lower bound).
    c32, (pp2,) = helper(1, "pubmin", ["--min", f"{big}x400", "--size", f"{big}x400", "--present-after", "700"])
    time.sleep(1.6)
    new = log()[mark:]
    f = frames()
    check("a minimum published before the window shows is read, not learned, and nothing overlaps",
          re.search(rf"window {pp2}: its app says at least {big}", new) is not None and re.search(rf"{pp2} \S+ won't go below", new) is None
          and pp1 in f and pp2 in f and overlap(f[pp1], f[pp2]) == 0,
          " | ".join(l.strip()[:110] for l in new.splitlines() if str(pp2) in l and ("says" in l or "below" in l)) or "no line")
    close([pp1, pp2], c31, c32)

    ctl("workspace", 1); ctl("ffm", "on")
    left = [w for w in (a, m, m2, n, o, p, q, s1, s2, k1, k2, x1, g1, g2, r1, r2, l1, l2, l3, l4, l5, l6, o2, m3, n2, a2, m4) if w in frames()]
    check("test windows cleaned up", not left, f"left: {left}" if left else "")
    failed = [n for n, ok in results if not ok]
    print(f"\n{len(results) - len(failed)}/{len(results)} passed" + (f"; FAILED: {failed}" if failed else ""))
    print(f"daemon log: {LOG}")
    sys.exit(1 if failed else 0)

def cleanup():
    """Whatever happened: close every test window by id, stop the helpers, go back to
    workspace 1, and leave the user's Miter running."""
    for cmdfile, logfile in HELPERS:
        if os.path.exists(logfile):
            for w in re.findall(r"WIN idx=\d+ wid=(\d+)", open(logfile).read()): ctl("close", w)
    time.sleep(0.6)
    for cmdfile, _ in HELPERS: open(cmdfile, "a").write("stop\n")
    time.sleep(0.6)
    ctl("workspace", 1); ctl("ffm", "on")
    daemon.restore_user_daemon()

if __name__ == "__main__":
    try:
        main()
    finally:
        cleanup()
