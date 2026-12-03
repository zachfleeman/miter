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

    daemon.ctl("focus", a); time.sleep(0.3); daemon.ctl("ffm", "on"); time.sleep(0.2)
    def topmost(x, y):          # front-to-back order from the WindowServer
        for l in daemon.wmtool("list").splitlines():
            w, _, _, wx, wy, ww, wh = l.split()
            if int(wx) <= x < int(wx) + int(ww) and int(wy) <= y < int(wy) + int(wh): return int(w)
    r = frames()[c]
    cs = next(((r[0] + fx * r[2] // 8, r[1] + fy * r[3] // 8) for fx in range(1, 8) for fy in range(1, 8)
               if topmost(r[0] + fx * r[2] // 8, r[1] + fy * r[3] // 8) == c), (r[0] + r[2] // 2, r[1] + r[3] // 2))
    daemon.wmtool("move", *cs)       # a spot where C is on top (not under, say, the user's Xcode window)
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

    # Floating windows stay in front of the tiles: focus a tile of another app
    # (which brings that app forward) and the floating window is still above
    # it, without taking the keyboard focus.
    cmd2 = f"{TMP}/h2.cmd"; open(cmd2, "w").close()
    subprocess.Popen([f"{HERE}/helper", "1", cmd2, "--at", f"{d[0] + 300},{d[1] + 300}"],
                     stdout=open(f"{TMP}/h2.log", "w"), stderr=subprocess.STDOUT)
    wait(lambda: "READY" in open(f"{TMP}/h2.log").read(), 5)
    h2 = open(f"{TMP}/h2.log").read()
    (t,) = [int(x) for x in re.findall(r"WIN idx=\d+ wid=(\d+)", h2)]
    tpid = int(re.search(r"READY pid=(\d+)", h2)[1]); ids.append(t)
    wait(lambda: re.search(rf"\+ window {t} ", open(LOG).read()) is not None, 5)
    time.sleep(0.6)
    def order(): return [int(l.split()[0]) for l in daemon.wmtool("list").splitlines()]
    for target in (t,):           # a tile of another app (same-app floating windows stay behind its key window)
        daemon.ctl("focus", target); time.sleep(0.6)
        o = order(); front = int((daemon.wmtool("focused", 1) or "0").split()[0])
        target_pid = tpid if target == t else int(re.search(r"READY pid=(\d+)", open(f"{TMP}/h.log").read())[1])
        check(f"after focusing tile {target}: floating C is in front of it, and its app keeps focus",
              o.index(c) < o.index(target) and front == target_pid, f"front-to-back {o[:5]}, frontmost pid {front}")
finally:
    for w in ids: daemon.ctl("close", w)
    time.sleep(0.8); open(cmd, "a").write("stop\n")
    if os.path.exists(f"{TMP}/h2.cmd"): open(f"{TMP}/h2.cmd", "a").write("stop\n")
    time.sleep(0.8)
    daemon.ctl("ffm", "on")
    daemon.restore_user_daemon()

failed = [n for n, ok in results if not ok]
print(f"\n{len(results) - len(failed)}/{len(results)} passed" + (f"; FAILED: {failed}" if failed else ""))
