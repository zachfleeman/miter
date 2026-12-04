"""keep_floating_on_top = false, and Super+Shift+Space (toggle_focus_floating):
focusing a tile no longer brings another app's floating window back in front
of it (no hop); the key brings the floating windows forward and focuses the
last-used one; pressed again, it goes back to the tile. Test windows only.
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
    return cmd, hl, int(re.search(r"READY pid=(\d+)", text)[1]), [int(w) for w in re.findall(r"WIN idx=\d+ wid=(\d+)", text)]
def order(): return [int(l.split()[0]) for l in daemon.wmtool("list").splitlines()]
def frames(): return {int(l.split()[0]): tuple(int(x) for x in l.split()[3:7]) for l in daemon.wmtool("list").splitlines()}
def front(pid): return [int(x) for x in daemon.wmtool("focused", pid).split()[:2]]
def focused():
    daemon.ctl("dump"); time.sleep(0.3)
    return int(re.findall(r"^focused: (\d+)", log(), re.M)[-1])

daemon.build()
daemon.stop(); assert daemon.start(LOG, settings={"keep_floating_on_top": "false"}), "daemon didn't start"
H = int(daemon.wmtool("displays").split()[3])
cmds, ids = [], []
try:
    daemon.ctl("ffm", "off"); daemon.ctl("workspace", 7); time.sleep(0.5)
    acmd, alog, apid, (t,) = helper(1, "a"); cmds.append(acmd); ids.append(t)
    bcmd, blog, bpid, (f,) = helper(1, "b"); cmds.append(bcmd); ids.append(f)
    wait(lambda: all(re.search(rf"\+ window {w} ", log()) for w in (t, f)), 5)
    daemon.ctl("focus", f); time.sleep(0.4); daemon.ctl("float"); time.sleep(0.8)
    tf = frames()[t]
    open(bcmd, "a").write(f"move 0 {tf[0] + 100} {H - (tf[1] + 150) - 352}\n"); time.sleep(0.6)   # F over T
    mark = len(log())
    daemon.ctl("focus", t); time.sleep(0.8)
    daemon.wmtool("click", tf[0] + tf[2] - 120, tf[1] + tf[3] // 2); time.sleep(0.8)   # into T, clear of F
    o = order()
    check("off: clicking into the tile puts it over the floating window (left there)", o.index(t) < o.index(f), f"order {o[:4]}")
    check("off: no floating-window hop", "back in front of" not in log()[mark:])
    check("off: the tile has the keyboard", front(apid)[0] == apid and focused() == t, f"front {front(apid)}")
    daemon.ctl("focusfloat"); time.sleep(0.8)
    o = order()
    check("the key: the floating window comes to the front", o.index(f) < o.index(t), f"order {o[:4]}")
    check("...and has the keyboard", front(bpid)[0] == bpid and focused() == f, f"front {front(bpid)}")
    daemon.ctl("focusfloat"); time.sleep(0.8)
    check("pressed again: back to the tile", front(apid)[0] == apid and focused() == t, f"front {front(apid)}")
    daemon.ctl("workspace", 6); time.sleep(0.6)
    check("on a workspace with no floating windows: nothing happens",
          (daemon.ctl("focusfloat"), time.sleep(0.4), "focus floating: none showing" in log())[2])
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
