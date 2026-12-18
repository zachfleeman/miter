"""The border stays directly above the focused window as the window order changes: after
focusing tile T; after a click into T puts it over floating window F (the border comes with
it); when F is brought forward with no focus change or event (the app orders it front
itself: F is then in front of the border); when T raises itself the same way (the border
follows within the recheck). The order is read by this process; no screen capture. Test
windows only. Run under `caffeinate -di`.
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
def border_state():
    daemon.ctl("dump"); time.sleep(0.3)
    line = [l for l in log().splitlines() if l.startswith("border:")][-1]
    holes = [tuple(int(v) for v in re.split(r"[ ,x]", h.strip())) for h in re.findall(r"holes \[(.*?)\]", line)[0].split(";") if h.strip()]
    m = re.search(r"drawn inside holes (\d+), cut outside holes (\d+)", line)
    return holes, (int(m[1]), int(m[2])) if m else (None, None), line

def front(pid): return [int(x) for x in daemon.wmtool("focused", pid).split()[:2]]
def order(): return [int(l.split()[0]) for l in daemon.wmtool("list").splitlines()]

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
    open(bcmd, "a").write(f"move 0 {tf[0] - 100} {H - (tf[1] + 200) - 352}\n")   # straddles T's left edge
    time.sleep(0.6)
    daemon.ctl("focus", f); time.sleep(0.6)
    daemon.ctl("focus", t); time.sleep(0.8)
    def seen(): return f"order {order()[:3]}, border {daemon.border_of(t)}, {daemon.border_check()}"
    check("focus T: its border is directly above it", daemon.border_right(t), seen())
    spot = (tf[0] + tf[2] - 120, tf[1] + tf[3] // 2)                                 # T's right side, clear of F
    daemon.wmtool("click", *spot); time.sleep(0.7)
    o = order()
    check("click into T: T on top, its border with it (over F)", o.index(t) < o.index(f) and daemon.border_right(t), seen())
    open(bcmd, "a").write("front 0\n"); time.sleep(0.7)
    o = order(); st = daemon.stack(); stacked = [w for w, _, _, _ in st]; ring = daemon.border_of(t, st)
    check("F brought forward by its app, no focus change or event: in front of T's border",
          o.index(f) < o.index(t) and ring and stacked.index(f) < stacked.index(ring[0]) and daemon.border_right(t), seen())
    check("...and T still has the keyboard", front(apid)[0] == apid, f"front {front(apid)}")
    open(acmd, "a").write("front 0\n"); time.sleep(0.9)
    o = order()
    check("T brought forward by its app the same way: its border follows within the recheck",
          o.index(t) < o.index(f) and daemon.border_right(t), seen())
    open(bcmd, "a").write("front 0\n"); time.sleep(0.5)
    daemon.wmtool("click", *spot); time.sleep(0.7)
    o = order()
    check("click into T again: T on top, its border with it", o.index(t) < o.index(f) and daemon.border_right(t), seen())
finally:
    for w in ids: daemon.ctl("close", w)
    time.sleep(0.8)
    for c in cmds: open(c, "a").write("stop\n")
    time.sleep(0.6)
    daemon.ctl("workspace", 1)
    daemon.restore_user_daemon()

failed = [n for n, ok in results if not ok]
print(f"\n{len(results) - len(failed)}/{len(results)} passed" + (f"; FAILED: {failed}" if failed else ""))
print(f"daemon log: {LOG}")
