"""Floating windows in front cover the border: with tile T focused and another
app's floating window F over T's edge, F is cut out of T's border (checked by
Miter's own self-check of the cut outline: points sampled along the ring must
be cut inside F and drawn elsewhere). Moving F updates the cut. No screen
capture: this checks geometry, not pixels. Test windows only.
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
def border_state():
    daemon.ctl("dump"); time.sleep(0.3)
    line = [l for l in log().splitlines() if l.startswith("border:")][-1]
    holes = [tuple(int(v) for v in re.split(r"[ ,x]", h.strip())) for h in re.findall(r"holes \[(.*?)\]", line)[0].split(";") if h.strip()]
    m = re.search(r"drawn inside holes (\d+), cut outside holes (\d+)", line)
    return holes, (int(m[1]), int(m[2])) if m else (None, None), line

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
    ff = frames()[f]
    holes, (drawn_in, cut_out), line = border_state()
    check("F over T's edge is cut out of T's border", any(h == ff for h in holes), f"holes {holes}, F {ff}")
    check("...exactly: nothing drawn inside the hole, nothing cut elsewhere", drawn_in == 0 and cut_out == 0, line)
    move_f(tf[0] + tf[2] // 2, tf[1] + tf[3] + 400)   # down and away (macOS may keep it partly on screen)
    time.sleep(0.8)
    ff = frames()[f]; holes, (drawn_in, cut_out), line = border_state()
    def overlaps_border(r):
        o = (tf[0] - 4, tf[1] - 4, tf[2] + 8, tf[3] + 8)
        inner = (tf[0] + 4, tf[1] + 4, tf[2] - 8, tf[3] - 8)
        hits = r[0] < o[0] + o[2] and r[0] + r[2] > o[0] and r[1] < o[1] + o[3] and r[1] + r[3] > o[1]
        inside = r[0] >= inner[0] and r[1] >= inner[1] and r[0] + r[2] <= inner[0] + inner[2] and r[1] + r[3] <= inner[1] + inner[3]
        return hits and not inside
    want = [ff] if overlaps_border(ff) else []
    check("F moved (no focus change): the cut follows it to where it really is", [h for h in holes if h in want] == want
          and drawn_in == 0 and cut_out == 0, f"F now {ff}, holes {holes}")
    move_f(tf[0] + tf[2] - 200, tf[1] - 100)          # over T's top-right corner
    time.sleep(0.8)
    ff = frames()[f]; holes, (drawn_in, cut_out), line = border_state()
    check("F over another edge: cut there instead", any(h == ff for h in holes) and drawn_in == 0 and cut_out == 0, f"holes {holes}, F {ff}")
    daemon.ctl("focus", f); time.sleep(0.8)
    holes, (drawn_in, cut_out), line = border_state()
    check("focusing F itself: its own border isn't cut (T is behind it)", not holes, line)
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
