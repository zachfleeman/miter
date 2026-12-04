"""Same-app focus switches don't raise: with Miter managing, two tiled windows
of one app (X, Y) and another app's floating window F over Y. Focusing Y from
X must put the keyboard in Y (a typed key lands there), keep F in front, and
need no floating-window hop. Test windows only. Run under `caffeinate -di`.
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
def helper(n, tag, *extra):
    cmd, hl = f"{TMP}/{tag}.cmd", f"{TMP}/{tag}.log"; open(cmd, "w").close()
    subprocess.Popen([f"{HERE}/helper", str(n), cmd, *extra], stdout=open(hl, "w"), stderr=subprocess.STDOUT)
    wait(lambda: "READY" in open(hl).read(), 5)
    text = open(hl).read()
    return cmd, hl, int(re.search(r"READY pid=(\d+)", text)[1]), [int(w) for w in re.findall(r"WIN idx=\d+ wid=(\d+)", text)]
def order(): return [int(l.split()[0]) for l in daemon.wmtool("list").splitlines()]
def frames(): return {int(l.split()[0]): tuple(int(x) for x in l.split()[3:7]) for l in daemon.wmtool("list").splitlines()}
def front(pid): return [int(x) for x in daemon.wmtool("focused", pid).split()[:2]]
def keys(hl): return re.findall(r"KEY idx=(\d+)", open(hl).read())

daemon.build()
daemon.stop(); assert daemon.start(LOG), "daemon didn't start"
d = max(tuple(int(x) for x in l.split()) for l in daemon.wmtool("displays").splitlines())
cmds, ids = [], []
try:
    daemon.ctl("ffm", "off"); daemon.ctl("workspace", 7); time.sleep(0.5)     # an empty workspace
    acmd, alog, apid, (x, y) = helper(2, "a", "--at", f"{d[0] + 100},{d[1] + 150}"); cmds.append(acmd); ids += [x, y]
    wait(lambda: all(re.search(rf"\+ window {w} ", log()) for w in (x, y)), 5)
    bcmd, blog, bpid, (f,) = helper(1, "b", "--at", f"{d[0] + 100},{d[1] + 150}"); cmds.append(bcmd); ids.append(f)
    wait(lambda: re.search(rf"\+ window {f} ", log()) is not None, 5)
    daemon.ctl("focus", f); time.sleep(0.4); daemon.ctl("float"); time.sleep(0.8)
    fy = frames()[y]
    H = int(daemon.wmtool("displays").split()[3])
    open(bcmd, "a").write(f"move 0 {fy[0] + 60} {H - (fy[1] + 60) - 352}\n"); time.sleep(0.6)   # F over Y
    for attempt in range(4):                       # windows can settle in any order after launch
        daemon.ctl("focus", f); time.sleep(0.5)
        daemon.ctl("focus", x); time.sleep(0.8)
        o = order()
        if o.index(f) < o.index(y) and front(apid) == [apid, x]: break
    check("setup: F (floating, another app) in front of Y; X focused", o.index(f) < o.index(y) and front(apid) == [apid, x],
          f"order {o[:4]}, front {front(apid)}")
    for target, other, label in [(y, x, "X → Y"), (x, y, "Y → X"), (y, x, "X → Y again")]:
        mark, k0 = len(log()), len(keys(alog))
        daemon.ctl("focus", target); time.sleep(0.5)
        o = order(); fr = front(apid)
        daemon.wmtool("press", 40, "none"); time.sleep(0.3)
        ks = keys(alog)[k0:]
        idx = "0" if target == x else "1"
        check(f"{label}: keyboard in the target (typed key lands there)", ks[-1:] == [idx] and fr == [apid, target],
              f"keys {ks}, front {fr}")
        check(f"{label}: F stays in front of Y", o.index(f) < o.index(y), f"order {o[:4]}")
        check(f"{label}: no floating-window hop needed", "back in front of" not in log()[mark:])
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
