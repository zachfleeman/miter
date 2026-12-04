"""Floating-window navigation: directional focus reaches a floating window
from the tiles and gets back out, and focus-follows-mouse picks it (it sits
above the tiles). Test windows only, on the last display. Run under
`caffeinate -di`.
"""
import os, re, subprocess, sys, tempfile, time

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
import daemon

TMP = tempfile.mkdtemp(); LOG = f"{TMP}/daemon.log"
results = []
def check(name, ok, detail=""):
    results.append((name, bool(ok))); print(f"  {'PASS' if ok else 'FAIL'}  {name}  {detail}", flush=True)
def focused():
    daemon.ctl("dump"); time.sleep(0.3)
    m = re.findall(r"focused: (\S+)", open(LOG).read())
    return None if not m or m[-1] == "none" else int(m[-1])
def frames():
    return {int(l.split()[0]): tuple(int(x) for x in l.split()[3:7]) for l in daemon.wmtool("list").splitlines()}
def border():
    b = subprocess.run([f"{HERE}/bordertool", "snap"], capture_output=True, text=True).stdout.split(" | ")[0].split()
    return None if b[0] == "none" or float(b[4]) < 0.5 else tuple(float(x) for x in b[:4])
def hugs(b, r): return b is not None and max(abs(b[0] + 2 - r[0]), abs(b[1] + 2 - r[1]), abs(b[2] - 4 - r[2]), abs(b[3] - 4 - r[3])) <= 2
def wait(cond, secs=2.0):
    end = time.time() + secs
    while time.time() < end:
        if cond(): return True
        time.sleep(0.1)
    return bool(cond())

daemon.build()
d = max(tuple(int(x) for x in l.split()) for l in daemon.wmtool("displays").splitlines())
daemon.stop(); assert daemon.start(LOG), "daemon didn't start"
cmd = f"{TMP}/h.cmd"; open(cmd, "w").close()
subprocess.Popen([f"{HERE}/helper", "3", cmd, "--at", f"{d[0] + 100},{d[1] + 150}"],
                 stdout=open(f"{TMP}/h.log", "w"), stderr=subprocess.STDOUT)
wait(lambda: "READY" in open(f"{TMP}/h.log").read(), 5)
ids = [int(x) for x in re.findall(r"WIN idx=\d+ wid=(\d+)", open(f"{TMP}/h.log").read())]
wait(lambda: all(re.search(rf"\+ window {w} ", open(LOG).read()) for w in ids), 5)
a, b, c = ids
try:
    daemon.ctl("ffm", "off"); daemon.ctl("focus", c); time.sleep(0.4)
    daemon.ctl("float"); time.sleep(0.8)
    fr = frames(); tiles = [w for w in (a, b)]
    print(f"  floating C {fr[c]}, tiles A {fr[a]} B {fr[b]}")

    reached, came_back = [], []
    for t in tiles:
        for direction in ("left", "right", "up", "down"):
            daemon.ctl("focus", t); time.sleep(0.25)
            daemon.ctl("focus", direction); time.sleep(0.3)
            if focused() == c: reached.append((t, direction))
    check("directional focus reaches the floating window from a tile", bool(reached), str(reached))
    for direction in ("left", "right", "up", "down"):
        daemon.ctl("focus", c); time.sleep(0.25)
        daemon.ctl("focus", direction); time.sleep(0.3)
        f = focused()
        if f is not None and f != c: came_back.append((direction, f))   # any other window (the user's count too)
    check("directional focus gets from the floating window back to a tile", bool(came_back), str(came_back))
    daemon.ctl("focus", c); time.sleep(0.4)
    check("border around the focused floating window", wait(lambda: hugs(border(), frames()[c])), f"{border()} {frames()[c]}")

    daemon.ctl("focus", a); time.sleep(0.3)
    open(cmd, "a").write("front 2\n"); time.sleep(0.4)      # C in front of the tiles (focusing A can put A over it)
    daemon.ctl("ffm", "on"); time.sleep(0.2)
    def topmost(x, y):          # front-to-back order from the WindowServer
        for l in daemon.wmtool("list").splitlines():
            w, _, _, wx, wy, ww, wh = l.split()
            if int(wx) <= x < int(wx) + int(ww) and int(wy) <= y < int(wy) + int(wh): return int(w)
    def spot_on_c():
        r = frames()[c]
        return next(((r[0] + fx * r[2] // 8, r[1] + fy * r[3] // 8) for fx in range(1, 8) for fy in range(1, 8)
                     if topmost(r[0] + fx * r[2] // 8, r[1] + fy * r[3] // 8) == c), None)
    cs = spot_on_c()
    for _ in range(5):               # its app can put its key window back over C: ask again until C is on top
        if cs: break
        open(cmd, "a").write("front 2\n"); time.sleep(0.4)
        cs = spot_on_c()
    if cs is None:
        check("setup: floating C on top somewhere", False, f"order {[l.split()[0] for l in daemon.wmtool('list').splitlines()][:4]}")
    else:
        # Get there with focus-follows-mouse off: gliding across a tile of C's own
        # app would focus that tile, which macOS then keeps in front of C.
        daemon.ctl("ffm", "off"); daemon.wmtool("move", *cs); daemon.ctl("ffm", "on"); time.sleep(0.2)
        daemon.wmtool("move", cs[0] + 6, cs[1] + 6)
        check("focus follows mouse onto the floating window", wait(lambda: focused() == c), f"{focused()}")
    # a tile spot not under the floating window
    fr = frames()
    spot = next(((x, y) for t in tiles for (x, y) in
                 [(fr[t][0] + fx * fr[t][2] // 8, fr[t][1] + fy * fr[t][3] // 8) for fx in range(1, 8) for fy in range(1, 8)]
                 if topmost(x, y) == t), None)
    if spot:
        daemon.wmtool("move", *spot)
        target = next(t for t in tiles if fr[t][0] <= spot[0] <= fr[t][0] + fr[t][2] and fr[t][1] <= spot[1] <= fr[t][1] + fr[t][3])
        check("...and back onto a tile next to it", wait(lambda: focused() == target), f"{focused()} (wanted {target})")
    daemon.ctl("ffm", "off")

    # A tile covering the floating window: the pointer over that spot focuses the tile
    # (the WindowServer's top window wins, not the floating window underneath).
    daemon.ctl("focus", a); time.sleep(0.5)                 # A in front of C (same app: key window on top)
    daemon.ctl("focus", b); time.sleep(0.5)
    fa, fc = frames()[a], frames()[c]
    spot = next(((x, y) for x in range(max(fa[0], fc[0]) + 20, min(fa[0] + fa[2], fc[0] + fc[2]) - 20, 20)
                 for y in range(max(fa[1], fc[1]) + 40, min(fa[1] + fa[3], fc[1] + fc[3]) - 20, 20)
                 if topmost(x, y) == a), None)
    if spot is None:
        check("setup: a spot where tile A covers floating C", False, f"A {fa} C {fc}")
    else:
        daemon.ctl("ffm", "on"); time.sleep(0.2)
        daemon.wmtool("move", *spot)
        check("pointer where a tile covers the floating window: the tile gets focus", wait(lambda: focused() == a), f"{focused()} (wanted {a})")
        daemon.ctl("ffm", "off")

finally:
    for w in ids: daemon.ctl("close", w)
    time.sleep(0.8); open(cmd, "a").write("stop\n")
    if os.path.exists(f"{TMP}/h2.cmd"): open(f"{TMP}/h2.cmd", "a").write("stop\n")
    time.sleep(0.8)
    daemon.ctl("ffm", "on")
    daemon.restore_user_daemon()

failed = [n for n, ok in results if not ok]
print(f"\n{len(results) - len(failed)}/{len(results)} passed" + (f"; FAILED: {failed}" if failed else ""))
