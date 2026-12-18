#!/usr/bin/env python3
"""Daemon regression checks, run against the live desktop.

Restarts the daemon, adds test windows (two helper apps), checks behaviour
through an independent observer (wmtool / the WindowServer / the apps
themselves), closes every test window by id, and leaves the daemon running.

    python3 probes/regress.py

Builds and runs build/Miter.app (see daemon.py for why).
"""
import os, re, subprocess, sys, tempfile, threading, time

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
PROBES = f"{ROOT}/probes"
sys.path.insert(0, PROBES)
import daemon
MITER = daemon.BIN
TMP = tempfile.mkdtemp(prefix="miter-regress-")
# Workspaces the test uses, empty by convention, so it never stacks, drags or
# hides the user's windows (it switches back to workspace 1 at the end).
W1, W2, W3 = 8, 9, 10
HELPERS = []          # (cmdfile, logfile) of every helper started, for cleanup
LOG = f"{TMP}/miter.log"
results = []

def run(*a, **kw): return subprocess.run(list(map(str, a)), capture_output=True, text=True, **kw).stdout
def ctl(*a): run(MITER, "ctl", *a)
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
    results.append((name, ok))
    print(f"  {'PASS' if ok else 'FAIL'}  {name}" + (f"  ({detail})" if detail else ""))

def frames():
    out = {}
    for line in wm("list").splitlines():
        wid, pid, owner, x, y, w, h = line.split()
        if owner.lower() == "miter": continue          # the border and covers are ours
        out[int(wid)] = (int(x), int(y), int(w), int(h))
    return out

DISPLAYS = []
def parked(f):
    """Hidden = at most a sliver on every display."""
    x, y, w, h = f
    for dx, dy, dw, dh in DISPLAYS:
        vw = min(x + w, dx + dw) - max(x, dx)
        vh = min(y + h, dy + dh) - max(y, dy)
        if vw > 45 and vh > 40: return False
    return True

def start_daemon(): return daemon.start(LOG, workspace=None)   # uses its own workspaces (W1-W3)
def stop_daemon(): daemon.stop()

def helper(count, cmdfile, logfile, extra=()):
    open(cmdfile, "w").close()
    HELPERS.append((cmdfile, logfile))
    flags = " ".join(extra)
    subprocess.Popen(f"nohup '{PROBES}/helper' {count} '{cmdfile}' {flags} > '{logfile}' 2>&1 &", shell=True)
    wait(lambda: "READY" in open(logfile).read() if os.path.exists(logfile) else False, 5)
    text = open(logfile).read()
    pid = int(re.search(r"READY pid=(\d+)", text)[1])
    return pid, [int(w) for w in re.findall(r"WIN idx=\d+ wid=(\d+)", text)]

def registered(wid): return re.search(rf"\+ window {wid} ", log())

def main():
    daemon.build()
    DISPLAYS.extend(tuple(map(int, l.split())) for l in wm("displays").splitlines())
    stop_daemon()
    assert start_daemon(), "daemon didn't start"
    ctl("ffm", "off")
    ctl("workspace", W1); time.sleep(0.5)
    ctl("layout", "dwindle")                    # whatever an earlier run left there
    h1, (a, b) = helper(2, f"{TMP}/h1.cmd", f"{TMP}/h1.log")
    h2, (c,) = helper(1, f"{TMP}/h2.cmd", f"{TMP}/h2.log")
    assert wait(lambda: all(registered(w) for w in (a, b, c)), 5), "test windows not registered"
    time.sleep(0.6)
    print(f"test windows: A={a} B={b} (app {h1}), C={c} (app {h2})")

    # 1. Focus
    def focused(pid): return tuple(map(int, wm("focused", pid).split()))
    ctl("focus", c); ok = wait(lambda: focused(h2)[0] == h2 and focused(h2)[1] == c, 2)
    check("focus across apps (A's app → C)", bool(ok), f"front/focused/main = {focused(h2)}")
    ctl("focus", a); ok = wait(lambda: focused(h1)[0] == h1 and focused(h1)[1] == a, 2)
    check("focus across apps (C's app → A)", bool(ok), f"{focused(h1)}")
    ctl("focus", b); ok = wait(lambda: focused(h1)[1] == b, 2)
    check("focus within one app (A → B)", bool(ok), f"{focused(h1)}")
    ctl("focus", a); ok = wait(lambda: focused(h1)[1] == a, 2)
    check("focus within one app (B → A)", bool(ok), f"{focused(h1)}")

    # 2. New-window placement (Ghostty: has File › New Window)
    if "Ghostty.app/Contents/MacOS/ghostty" in run("ps", "-axo", "comm"):
        times = []
        for i in range(6):
            mark = len(log())
            watch = subprocess.Popen([f"{PROBES}/wmtool", "watchnew", "Ghostty", "1500"], stdout=subprocess.PIPE, text=True)
            time.sleep(0.25)
            ctl("newwindow", "com.mitchellh.ghostty")
            out, _ = watch.communicate()
            new = log()[mark:]
            m = re.search(r"fast-placed window (\d+) in its slot: ([\d.]+) ms after the event", new)
            took = re.search(r"window (\d+) took its reserved slot", new)
            wid = int(m[1]) if m else (int(took[1]) if took else None)
            if m: times.append(float(m[2]))
            check(f"new window {i + 1}: placed in its reserved slot", bool(m and took), m[0] if m else new.strip()[-160:])
            if wid:
                wait(lambda: registered(wid), 2)
                ctl("close", wid)
                wait(lambda: re.search(rf"- window {wid}\b", log()), 2)
            time.sleep(0.6)
        if times:
            check("new windows placed promptly (all < 60 ms after the app's event)", max(times) < 60, f"{min(times):.1f}–{max(times):.1f} ms")
    else:
        print("  SKIP  new-window placement (Ghostty isn't running)")

    # 3. Workspaces
    ctl("focus", a); time.sleep(0.3)
    ctl("move", W2, "nofollow")
    check("move A to workspace 2 (no follow) parks it", bool(wait(lambda: parked(frames()[a]), 2)), f"A at {frames().get(a)}")
    ctl("workspace", W2)
    ok = wait(lambda: not parked(frames()[a]) and parked(frames()[b]) and parked(frames()[c]), 2)
    check("switch to workspace 2: A shown, B and C parked", bool(ok), f"A {frames()[a]}, B {frames()[b]}")
    ctl("workspace", W1)
    ok = wait(lambda: parked(frames()[a]) and not parked(frames()[b]) and not parked(frames()[c]), 2)
    check("back to workspace 1: B and C shown, A parked", bool(ok))
    ctl("workspace", W2); time.sleep(0.4); ctl("focus", a); time.sleep(0.3); ctl("move", W1)
    check("move A back to workspace 1 (follow)", bool(wait(lambda: not parked(frames()[a]) and not parked(frames()[b]), 2)))

    # 4. Drag swap
    time.sleep(0.6)
    fa, fb = frames()[a], frames()[b]
    wm("drag", fa[0] + fa[2] // 2, fa[1] + 14, fb[0] + fb[2] // 2, fb[1] + fb[3] // 2)
    ok = wait(lambda: abs(frames()[a][0] - fb[0]) <= 4 and abs(frames()[a][1] - fb[1]) <= 4
                      and abs(frames()[b][0] - fa[0]) <= 4 and abs(frames()[b][1] - fa[1]) <= 4, 3)
    check("drag A onto B swaps them", bool(ok), f"A {frames()[a]} B {frames()[b]}")

    # 4b. A button held somewhere else while a layout moves windows isn't a drag.
    time.sleep(0.8)
    f0 = frames(); fa, fb, fc = f0[a], f0[b], f0[c]
    mark = len(log())
    held = threading.Thread(target=lambda: wm("hold", fc[0] + fc[2] // 2, fc[1] + fc[3] // 2, 1500)); held.start()
    time.sleep(0.4)
    ctl("focus", a); time.sleep(0.1)
    ctl("swap", "right" if fb[0] > fa[0] + 4 else "left" if fb[0] < fa[0] - 4 else "down" if fb[1] > fa[1] else "up")
    held.join(); time.sleep(1.0)
    f1 = frames(); new = log()[mark:]
    check("button held on C while A and B swap: no drag, C stays, A and B end swapped",
          "drag started" not in new and "dropped" not in new and "split adjusted" not in new and f1[c] == fc and f1[a] != fa,
          f"A {fa} → {f1[a]}, B {fb} → {f1[b]}, C {fc} → {f1[c]}; " + " | ".join(l.split("] ", 1)[-1][13:] for l in new.splitlines() if "drag" in l or "dropped" in l or "swap" in l)[:300])

    # 4c. A real drag begun while the layout is still placing the window is still a drag:
    # taken up at a later move, or (a quick one, over within the half second) at the release.
    for pause, steps in ((0.25, 8), (0.2, 3)):
        time.sleep(0.8)
        f0 = frames(); fa, fb, fc = f0[a], f0[b], f0[c]
        mark = len(log())
        ctl("focus", a); time.sleep(0.3)
        ctl("swap", "right" if fb[0] > fa[0] + 4 else "left" if fb[0] < fa[0] - 4 else "down" if fb[1] > fa[1] else "up")
        time.sleep(pause)                            # the button goes down as A comes to rest at B's place
        wm("drag", fb[0] + fb[2] // 2, fb[1] + 14, fc[0] + fc[2] // 2, fc[1] + fc[3] // 2, steps)
        ok = wait(lambda: frames()[a][:2] == fc[:2] and frames()[c][:2] == fb[:2] and frames()[b][:2] == fa[:2], 3)
        new = log()[mark:]
        check(f"A dragged onto C right after a swap ({steps} steps): dropped there", bool(ok) and "drag started" in new,
              f"A {frames()[a]} (C was {fc}), C {frames()[c]} (B was {fb}); " + " | ".join(l.split("] ", 1)[-1][:60] for l in new.splitlines() if "drag " in l or "dropped" in l or "swap" in l)[:400])

    # 4d. A quick drag of C that begins and ends while a resize is placing it: taken for a
    # drag (swapped) or not (written back a second later), but never left off its tile.
    time.sleep(0.8)
    f0 = frames(); fa, fb, fc = f0[a], f0[b], f0[c]
    mark = len(log())
    ctl("focus", c); time.sleep(0.4)
    quick = threading.Thread(target=lambda: wm("drag", fc[0] + fc[2] // 2, fc[1] + 14, fa[0] + fa[2] // 2, fa[1] + fa[3] // 2, 3)); quick.start()
    time.sleep(0.12)
    ctl("resize", 30, "width")
    quick.join()
    def tiles_ok():
        # Each window's real frame is the tile Miter has it in.
        ctl("dump"); time.sleep(0.25)
        last = log().rsplit("focused:", 1)[-1]
        t = {int(m[1]): tuple(map(int, m.groups()[1:])) for m in re.finditer(r"(?m)^\s+(\d+) \S.*?\((-?\d+),(-?\d+) (\d+)x(\d+)\)", last)}
        fr = frames()
        return all(fr.get(w) == t.get(w) for w in (a, b, c))
    ok = wait(tiles_ok, 4); time.sleep(1.5)
    new = log()[mark:]
    how = "taken for a drag" if "drag started" in new else "written back" if "putting it back" in new else "not moved"
    check(f"a quick drag during a resize of the same tile leaves every window on a tile ({how})", bool(ok) and tiles_ok(),
          f"A {frames()[a]} B {frames()[b]} C {frames()[c]}; was {fa} {fb} {fc}; " + " | ".join(l.split("] ", 1)[-1][:70] for l in new.splitlines() if "drag " in l or "dropped" in l or "putting" in l or "resize" in l)[:400])

    # 5. Stacks (toggle_stack / join_window / unjoin_windows)
    def overlap(f, g):
        w = min(f[0] + f[2], g[0] + g[2]) - max(f[0], g[0])
        h = min(f[1] + f[3], g[1] + g[3]) - max(f[1], g[1])
        return max(0, w) * max(0, h) / min(f[2] * f[3], g[2] * g[3])
    tiled = lambda: [w for w in frames() if w in (a, b, c) or w in frames()]
    def tiled_now():
        # The windows miter tiles on the showing workspaces (from its dump), so a
        # floating window of the user's (e.g. Xcode's) doesn't count as overlap.
        ctl("dump"); time.sleep(0.25)
        last = log().rsplit("focused:", 1)[-1]
        return {int(m) for m in re.findall(r"^  (\d+) ", last, re.M)}
    def any_overlap():
        fr = frames(); tiled = tiled_now()
        ws = [w for w in fr if not parked(fr[w]) and w in tiled]
        return max([overlap(fr[x], fr[y]) for i, x in enumerate(ws) for y in ws[i + 1:]] or [0])
    time.sleep(0.6)
    ctl("focus", a); time.sleep(0.3); ctl("stack")
    stacked = wait(lambda: any_overlap() > 0.5, 2)
    time.sleep(0.6)                       # let the layout animation finish
    fr = frames()
    mates = [w for w in fr if w != a and overlap(fr[a], fr[w]) > 0.5]
    check("stack: the focused window and its neighbour cascade", bool(stacked and mates),
          f"A {fr[a]}, stacked with {mates}")
    if mates:
        group = sorted([a] + mates, key=lambda w: (fr[w][0], fr[w][1]))
        steps = [max(abs(fr[x][0] - fr[y][0]), abs(fr[x][1] - fr[y][1])) for x, y in zip(group, group[1:])]
        check("stack: members offset by the stack offset (30 px)", all(28 <= d <= 32 for d in steps),
              f"steps {steps}")
    ctl("stack")
    check("stack again: back to separate tiles", bool(wait(lambda: any_overlap() < 0.05, 2)))
    time.sleep(0.4)
    fr = frames(); fc, fb = fr[c], fr[b]
    dxc, dyc = (fb[0] + fb[2] / 2) - (fc[0] + fc[2] / 2), (fb[1] + fb[3] / 2) - (fc[1] + fc[3] / 2)
    direction = ("right" if dxc > 0 else "left") if abs(dxc) > abs(dyc) else ("down" if dyc > 0 else "up")
    ctl("focus", c); time.sleep(0.3); ctl("join", direction)
    def joined():
        fr = frames()
        tiled = tiled_now()
        return next((w for w in fr if w != c and w in tiled and not parked(fr[w]) and overlap(fr[c], fr[w]) > 0.5), None)
    mate = wait(joined, 2)
    order = [int(l.split()[0]) for l in wm("list").splitlines()]
    check(f"join {direction}: C stacks with its neighbour, in front", bool(mate) and order.index(c) < order.index(mate),
          f"C {frames()[c]} with {mate}")
    ctl("unjoin")
    check("unjoin: C back in its own tile", bool(wait(lambda: joined() is None, 2)))
    time.sleep(0.4)

    # 6. Extras: border, master-stack, scratchpad
    def border_frame():
        part = run(f"{PROBES}/bordertool", "snap").split(" | ")[0].split()
        return None if not part or part[0] == "none" else tuple(int(float(v)) for v in part[:4])
    def around(bf, f):
        return bf and all(abs(x - y) <= 4 for x, y in zip(bf, (f[0] - 2, f[1] - 2, f[2] + 4, f[3] + 4)))
    ctl("focus", b); time.sleep(0.4)
    if border_frame() is None:
        print("  SKIP  border (turned off in the config)")
    else:
        for w in (b, a):
            ctl("focus", w)
            ok = wait(lambda: around(border_frame(), frames()[w]), 2)
            check(f"border surrounds the focused window ({'A' if w == a else 'B'})", bool(ok),
                  f"border {border_frame()} window {frames()[w]}")
    ctl("layout", "master")
    def master_ok():
        dx, dy, dw, dh = map(int, wm("displays").split()[:4])
        fr = frames(); ws = [w for w in fr if not parked(fr[w])]
        full = [w for w in ws if fr[w][3] > 0.85 * dh and fr[w][0] < dx + 20]
        # A learned minimum in the stack column (e.g. Music open) narrows the master.
        lo = 0.30 if "won't go below" in log() else 0.50
        return len(full) == 1 and lo < fr[full[0]][2] / dw < 0.60
    time.sleep(0.6)
    check("master-stack: one master on the left, ~55% wide", bool(wait(master_ok, 2)),
          f"{ {w: frames()[w] for w in frames()} }")
    ctl("layout", "dwindle"); time.sleep(0.6)
    ctl("focus", c); time.sleep(0.3); ctl("toscratch")
    check("move C to the scratchpad hides it", bool(wait(lambda: parked(frames()[c]), 2)))
    ctl("scratchpad")
    check("scratchpad shows C over the workspace", bool(wait(lambda: not parked(frames()[c]), 2)), f"C {frames()[c]}")
    ctl("scratchpad")
    check("scratchpad hides C again", bool(wait(lambda: parked(frames()[c]), 2)))
    time.sleep(0.4)

    # 7. Quit restores parked windows
    ctl("focus", a); time.sleep(0.3); ctl("move", W2, "nofollow")
    wait(lambda: parked(frames()[a]), 2)
    stop_daemon()
    check("quitting brings parked windows back on screen", not parked(frames()[a]), f"A at {frames()[a]}")

    # 8. Restart: A goes back to workspace 2 (hidden), B stays on 1, C stays in
    # the (hidden) scratchpad.
    start_daemon()
    wait(lambda: all(registered(w) for w in (a, b, c)), 5)
    ok = wait(lambda: parked(frames()[a]) and not parked(frames()[b]) and parked(frames()[c]), 3)
    check("restart puts windows back on their workspaces (and C in the scratchpad)", bool(ok),
          f"A {frames()[a]}, C {frames()[c]}")
    ctl("scratchpad")
    check("after restart, the scratchpad still shows C", bool(wait(lambda: not parked(frames()[c]), 2)), f"C {frames()[c]}")
    ctl("scratchpad")

    # 9. Minimum size: a window that won't shrink below 900 px wide gets at
    # least that, and no tile overlaps another or leaves the screen.
    # On an empty workspace, so the user's own windows (and their minimums) don't count.
    ctl("workspace", W3); time.sleep(0.5)
    h3, (m, m2, m3) = helper(3, f"{TMP}/h3.cmd", f"{TMP}/h3.log", extra=["--min", "900x400"])
    wait(lambda: all(registered(w) for w in (m, m2, m3)), 5)
    def min_ok():
        fr = frames(); dx, dy, dw, dh = map(int, wm("displays").split()[:4])
        vis = {w: r for w, r in fr.items() if not parked(r)}
        if m not in vis or vis[m][2] < 900: return False
        ws = list(vis)
        overl = any(overlap(vis[x], vis[y]) > 0.01 for i, x in enumerate(ws) for y in ws[i + 1:])
        def within(r, d): return r[0] >= d[0] - 2 and r[0] + r[2] <= d[0] + d[2] + 2 and r[1] + r[3] <= d[1] + d[3] + 2
        off = any(not any(within(r, d) for d in DISPLAYS) for r in vis.values())
        return not overl and not off
    check("min size: 900 px window keeps 900 px, no overlap or overflow", bool(wait(min_ok, 4)),
          f"{ {w: r for w, r in frames().items() if not parked(r)} }")
    for w in (m, m2, m3): ctl("close", w)
    time.sleep(0.6)
    open(f"{TMP}/h3.cmd", "a").write("stop\n")
    ctl("workspace", W1); time.sleep(0.5)

    # Clean up: close test windows by id, stop the helpers.
    for w in (a, b, c): ctl("close", w)
    time.sleep(0.6)
    for f in ("h1.cmd", "h2.cmd"): open(f"{TMP}/{f}", "a").write("stop\n")
    time.sleep(1)
    ctl("ffm", "on")
    left = [w for w in (a, b, c) if w in frames()]
    check("test windows cleaned up", not left, f"left: {left}" if left else "")

    # Hand back to one quiet daemon (never leave the --verbose test daemon running).
    daemon.restore_user_daemon()

    failed = [n for n, ok in results if not ok]
    print(f"\n{len(results) - len(failed)}/{len(results)} passed" + (f"; FAILED: {failed}" if failed else ""))
    print(f"daemon log: {LOG}")
    sys.exit(1 if failed else 0)

def cleanup():
    """Whatever happened: close every test window by id, stop the helpers,
    go back to workspace 1, and leave the user's Miter running."""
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
