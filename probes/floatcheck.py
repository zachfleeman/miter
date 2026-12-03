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
        if f in tiles: came_back.append((direction, f))
    check("directional focus gets from the floating window back to a tile", bool(came_back), str(came_back))
    daemon.ctl("focus", c); time.sleep(0.4)
    check("border around the focused floating window", wait(lambda: hugs(border(), frames()[c])), f"{border()} {frames()[c]}")

    daemon.ctl("focus", a); time.sleep(0.3); daemon.ctl("ffm", "on"); time.sleep(0.2)
    r = frames()[c]; daemon.wmtool("move", r[0] + r[2] // 2, r[1] + r[3] // 2)
    check("focus follows mouse onto the floating window", wait(lambda: focused() == c), f"{focused()}")
    # a tile spot not under the floating window
    fr = frames()
    spot = next(((x, y) for t in tiles for (x, y) in
                 [(fr[t][0] + 30, fr[t][1] + 30), (fr[t][0] + fr[t][2] - 30, fr[t][1] + fr[t][3] - 30)]
                 if not (r[0] <= x <= r[0] + r[2] and r[1] <= y <= r[1] + r[3])), None)
    if spot:
        daemon.wmtool("move", *spot)
        target = next(t for t in tiles if fr[t][0] <= spot[0] <= fr[t][0] + fr[t][2] and fr[t][1] <= spot[1] <= fr[t][1] + fr[t][3])
        check("...and back onto a tile next to it", wait(lambda: focused() == target), f"{focused()} (wanted {target})")
    daemon.ctl("ffm", "off")
finally:
    for w in ids: daemon.ctl("close", w)
    time.sleep(0.8); open(cmd, "a").write("stop\n"); time.sleep(0.8)
    daemon.ctl("ffm", "on")
    daemon.restore_user_daemon()

failed = [n for n, ok in results if not ok]
print(f"\n{len(results) - len(failed)}/{len(results)} passed" + (f"; FAILED: {failed}" if failed else ""))
