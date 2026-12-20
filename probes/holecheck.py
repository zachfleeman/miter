"""Floating windows in front cover the border: with tile T focused and another
app's floating window F over T's edge and in front of it, T's border is
directly above T in the window order, so behind F (the order is read by this
process, and Miter's self-check counts ring samples over F: none). Wherever F
moves, and when F is focused instead. No screen capture: this checks the
window order and geometry, not pixels. Test windows only.
Run under `caffeinate -di`.
"""
import os, re, subprocess, sys, tempfile, time

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
import daemon

TMP = tempfile.mkdtemp(); LOG = f"{TMP}/daemon.log"
results = []
def check(name, ok, detail=""):
    results.append((name, bool(ok))); print(f"  {'PASS' if ok else 'FAIL'}  {name}  {detail}", flush=True)
def log(): return open(LOG).read()
def wait(cond, secs=3.0):
    end = time.time() + secs
    while time.time() < end:
        if cond(): return True
        time.sleep(0.1)
    return bool(cond())
def helper(n, tag):
    cmd, hl = f"{TMP}/{tag}.cmd", f"{TMP}/{tag}.log"; open(cmd, "w").close()
    subprocess.Popen([f"{HERE}/helper", str(n), cmd], stdout=open(hl, "w"), stderr=subprocess.STDOUT)
    wait(lambda: "READY" in open(hl).read(), 5)
    text = open(hl).read()
    return cmd, int(re.search(r"READY pid=(\d+)", text)[1]), [int(w) for w in re.findall(r"WIN idx=\d+ wid=(\d+)", text)]
def frames(): return {int(l.split()[0]): tuple(int(x) for x in l.split()[3:7]) for l in daemon.wmtool("list").splitlines()}
def behind(front, wid):
    """Is `wid`'s border directly above it and behind `front`? With what was read."""
    st = daemon.stack(); ids = [w for w, _, _, _ in st]
    ring = daemon.border_of(wid, st)
    ok = bool(ring) and ring[1] == 0 and ids.index(front) < ids.index(ring[0])
    return ok, f"border {ring}, order {[w for w in ids if w in (front, wid) or (ring and w == ring[0])]}"

daemon.build()
daemon.stop(); assert daemon.start(LOG), "daemon didn't start"
H = int(daemon.wmtool("displays").split()[3])
cmds, ids = [], []
try:
    daemon.ctl("ffm", "off"); daemon.ctl("workspace", 7); time.sleep(0.5)
    acmd, apid, (t,) = helper(1, "a"); cmds.append(acmd); ids.append(t)
    bcmd, bpid, (f,) = helper(1, "b"); cmds.append(bcmd); ids.append(f)
    wait(lambda: all(re.search(rf"\+ window {w} ", log()) for w in (t, f)), 5)
    daemon.ctl("focus", f); time.sleep(0.4); daemon.ctl("float"); time.sleep(0.8)
    tf = frames()[t]
    def move_f(ax, ay):
        open(bcmd, "a").write(f"move 0 {ax} {H - ay - 352}\n")
    move_f(tf[0] - 100, tf[1] + 200)                  # straddles T's left edge
    time.sleep(0.6)
    daemon.ctl("focus", t); time.sleep(0.6)
    open(bcmd, "a").write("front 0\n"); time.sleep(0.8)          # F's app brings it in front of T
    ok, seen = behind(f, t)
    check("F over T's edge, in front of T: T's border is directly above T, behind F", ok, seen)
    b = daemon.border_check()
    check("...on T's frame, none of the ring over F", b and b["off"] <= 1 and b["over"] == 0 and b["under"] == 0 and b["samples"] > 0, f"{b}")
    move_f(tf[0] + tf[2] // 2, tf[1] + tf[3] + 400)   # down and away (macOS may keep it partly on screen)
    time.sleep(0.8)
    ok, seen = behind(f, t); b = daemon.border_check()
    check("F moved (no focus change): still behind it", ok and b["over"] == 0 and b["under"] == 0, f"{seen}, {b}")
    move_f(tf[0] + tf[2] - 200, tf[1] - 100)          # over T's top-right corner
    time.sleep(0.8)
    ok, seen = behind(f, t); b = daemon.border_check()
    check("F over another edge: behind it there too", ok and b["over"] == 0 and b["under"] == 0, f"{seen}, {b}")
    daemon.ctl("focus", f); time.sleep(0.8)
    ok, seen = behind(f, t)                           # now T's border is gone; F's is above F
    check("focusing F itself: its border is directly above F, in front of T", daemon.border_right(f), f"{daemon.border_of(f)}, {daemon.border_check()}")
    # A sheet stays directly above its window, and raises it when it comes up (no command).
    daemon.ctl("focus", t); time.sleep(0.8)
    open(acmd, "a").write("sheet 0\n")
    wait(lambda: "SHEET" in open(f"{TMP}/a.log").read(), 3); time.sleep(0.8)
    sheet = int(re.search(r"SHEET wid=(\d+)", open(f"{TMP}/a.log").read())[1])
    st = daemon.stack(); order = [w for w, _, _, _ in st]; ring = daemon.border_of(t, st)
    between = order[order.index(ring[0]) + 1:order.index(t)] if ring and ring[1] >= 0 else None
    b = daemon.border_check()
    sheet_ok = (between == [sheet]) or (between == [] and sheet in order and ring and order.index(sheet) < order.index(ring[0]))
    check("a sheet comes up on T: T's border stays above T (not behind T) with sheet cleanly ordered",
          sheet_ok and b["off"] <= 1, f"border {ring}, between {between}, sheet_idx={order.index(sheet) if sheet in order else None}, {b}")
    time.sleep(2.0)                                   # F is near: the order is rechecked every 250 ms
    b2 = daemon.border_check()
    check("...and is left there (no more ordering)", b2["calls"] == b["calls"] and b2["place"] == b["place"], f"{b['calls']} → {b2['calls']} order calls, {b2['place']}")
finally:
    for w in ids: daemon.ctl("close", w)
    time.sleep(0.8)
    for c in cmds: open(c, "a").write("stop\n")
    time.sleep(0.6)
    daemon.ctl("workspace", 1); daemon.ctl("ffm", "on")
    daemon.restore_user_daemon()

failed = [n for n, ok in results if not ok]
print(f"\n{len(results) - len(failed)}/{len(results)} passed" + (f"; FAILED: {failed}" if failed else ""))
print(f"daemon log: {LOG}")
