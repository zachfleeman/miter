"""Dialogs (a real Open panel, the file picker apps use) are managed as
floating windows, left open, and brought forward by Super+Shift+Space. Test windows only. Run under `caffeinate -di`.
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

daemon.build()
daemon.stop(); assert daemon.start(LOG), "daemon didn't start"
cmds, ids = [], []
try:
    daemon.ctl("ffm", "off"); daemon.ctl("workspace", 7); time.sleep(0.5)
    acmd, alog, apid, (t,) = helper(1, "a"); cmds.append(acmd); ids.append(t)
    bcmd, blog, bpid, (w,) = helper(1, "b"); cmds.append(bcmd); ids.append(w)
    wait(lambda: all(re.search(rf"\+ window {x} ", log()) for x in (t, w)), 5)
    open(bcmd, "a").write("openpanel\n")
    wait(lambda: "PANEL wid=" in open(blog).read(), 5)
    p = int(re.search(r"PANEL wid=(\d+)", open(blog).read())[1])
    check("the Open panel is managed as a floating window",
          wait(lambda: re.search(rf"\+ window {p} .*floating", log()) is not None, 4), f"panel {p}")
    # Focusing another app's tile may cover it; Super+Shift+Space brings it back.
    daemon.ctl("focus", t); time.sleep(0.9)
    daemon.ctl("focusfloat"); time.sleep(0.9)
    o = order()
    check("focusfloat from another app's tile: the panel comes to the front", p in o and t in o and o.index(p) < o.index(t), f"order {o[:4]}")
    open(bcmd, "a").write("closepanel\n")
    check("closing the panel removes it", wait(lambda: re.search(rf"- window {p}\b", log()) is not None, 3))
    # A window with the AXDialog subrole (what Xcode's file picker reports)
    open(bcmd, "a").write("dialog\n")
    wait(lambda: "DIALOG wid=" in open(blog).read(), 4)
    dg = int(re.search(r"DIALOG wid=(\d+)", open(blog).read())[1]); ids.append(dg)
    check("an AXDialog window is managed as floating",
          wait(lambda: re.search(rf"\+ window {dg} .*floating", log()) is not None, 4), f"dialog {dg}")
    daemon.ctl("focus", t); time.sleep(0.9)
    daemon.ctl("focusfloat"); time.sleep(0.9)
    o = order()
    check("...and focusfloat brings it in front of another app's tile", dg in o and o.index(dg) < o.index(t), f"order {o[:4]}")
finally:
    for x in ids: daemon.ctl("close", x)
    time.sleep(0.8)
    for c in cmds: open(c, "a").write("stop\n")
    time.sleep(0.6)
    daemon.ctl("workspace", 1); daemon.ctl("ffm", "on")
    daemon.restore_user_daemon()

failed = [n for n, ok in results if not ok]
print(f"\n{len(results) - len(failed)}/{len(results)} passed" + (f"; FAILED: {failed}" if failed else ""))
print(f"daemon log: {LOG}")
