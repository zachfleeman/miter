"""A floating window opened by an app in the background (Xcode's Welcome
window, a dialog) comes up in front, focused, with keep_floating_on_top off
(Hyprland focuses new windows; macOS would leave it behind the focused app).
Test windows only. Run under `caffeinate -di`.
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
cmds, ids = [], []
try:
    daemon.ctl("ffm", "off"); daemon.ctl("workspace", 7); time.sleep(0.5)
    bcmd, blog, bpid, (w,) = helper(1, "b"); cmds.append(bcmd); ids.append(w)
    acmd, alog, apid, (t,) = helper(1, "a"); cmds.append(acmd); ids.append(t)
    wait(lambda: all(re.search(rf"\+ window {x} ", log()) for x in (t, w)), 5)
    daemon.ctl("focus", t); time.sleep(0.8)
    check("setup: A's tile focused, B in the background", front(apid)[0] == apid and focused() == t, f"front {front(apid)}")
    open(bcmd, "a").write("dialog\n")
    wait(lambda: "DIALOG wid=" in open(blog).read(), 4)
    dg = int(re.search(r"DIALOG wid=(\d+)", open(blog).read())[1]); ids.append(dg)
    check("B's new dialog is managed as floating", wait(lambda: re.search(rf"\+ window {dg} .*floating", log()) is not None, 4))
    time.sleep(0.8)
    o = order()
    check("...comes up in front of A's tile", dg in o and o.index(dg) < o.index(t), f"order {o[:4]}")
    check("...and is focused", front(bpid)[0] == bpid and focused() == dg, f"front {front(bpid)}")
    def border_around():
        daemon.ctl("dump"); time.sleep(0.3)
        m = re.findall(r"^border: around (-?\d+),(-?\d+) (\d+)x(\d+)", log(), re.M)
        return tuple(int(v) for v in m[-1]) if m else None
    check("...with the border around it", border_around() == frames()[dg], f"border {border_around()}, dialog {frames()[dg]}")
    # The app in front opens one itself (it has focus already; Miter learns of
    # it on the rescan): the border must move to it too.
    daemon.ctl("close", dg); wait(lambda: re.search(rf"- window {dg}\b", log()) is not None, 3)
    daemon.ctl("focus", w); time.sleep(0.8)
    check("setup: B's own tile focused", front(bpid)[0] == bpid and focused() == w, f"front {front(bpid)}")
    n0 = len(re.findall(r"DIALOG wid=", open(blog).read()))
    open(bcmd, "a").write("dialog\n")
    wait(lambda: len(re.findall(r"DIALOG wid=", open(blog).read())) > n0, 4)
    dg2 = int(re.findall(r"DIALOG wid=(\d+)", open(blog).read())[-1]); ids.append(dg2)
    wait(lambda: re.search(rf"\+ window {dg2} ", log()) is not None, 4); time.sleep(0.8)
    check("the front app's new dialog is focused, with the border around it",
          focused() == dg2 and border_around() == frames()[dg2], f"focused {focused()}, border {border_around()}, dialog {frames().get(dg2)}")
finally:
    for x in ids: daemon.ctl("close", x)
    time.sleep(0.8)
    for c in cmds: open(c, "a").write("stop\n")
    time.sleep(0.6)
    daemon.ctl("workspace", 1)
    daemon.restore_user_daemon()

failed = [n for n, ok in results if not ok]
print(f"\n{len(results) - len(failed)}/{len(results)} passed" + (f"; FAILED: {failed}" if failed else ""))
print(f"daemon log: {LOG}")
