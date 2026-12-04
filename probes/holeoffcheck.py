"""The border hides behind floating windows with keep_floating_on_top = false
too, following the window order as it changes: after focusing tile T the cut
matches the order; a click into T puts it over floating window F (no cut); F
brought forward with no focus change or event
(the app orders it front itself) gets cut out; a click into T puts T back on top (no cut).
Checked with Miter's geometry self-check, no screen capture. Test windows
only. Run under `caffeinate -di`.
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
daemon.stop(); assert daemon.start(LOG, settings={"keep_floating_on_top": "false"}), "daemon didn't start"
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
    o = order(); ff = frames()[f]; holes, (drawn_in, cut_out), line = border_state()
    want = [ff] if o.index(f) < o.index(t) else []
    check("focus T: the cut matches the order (F cut out only if F is in front)",
          [h for h in holes if h in want] == want and len(holes) == len(want) and drawn_in == 0 and cut_out == 0, f"order {o[:3]}, {line}")
    spot = (tf[0] + tf[2] - 120, tf[1] + tf[3] // 2)                                 # T's right side, clear of F
    daemon.wmtool("click", *spot); time.sleep(0.7)
    o = order(); holes, (drawn_in, cut_out), line = border_state()
    check("click into T: T on top, nothing cut", o.index(t) < o.index(f) and not holes and drawn_in == 0 and cut_out == 0,
          f"order {o[:3]}, {line}")
    open(bcmd, "a").write("front 0\n"); time.sleep(0.7)
    o = order(); ff = frames()[f]; holes, (drawn_in, cut_out), line = border_state()
    check("F brought forward by its app, no focus change or event: cut out within the recheck",
          o.index(f) < o.index(t) and any(h == ff for h in holes) and drawn_in == 0 and cut_out == 0, f"order {o[:3]}, {line}")
    check("...and T still has the keyboard", front(apid)[0] == apid, f"front {front(apid)}")
    daemon.wmtool("click", *spot); time.sleep(0.7)
    o = order(); holes, (drawn_in, cut_out), line = border_state()
    check("click into T again: T on top, the cut goes", o.index(t) < o.index(f) and not holes and drawn_in == 0 and cut_out == 0,
          f"order {o[:3]}, {line}")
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
