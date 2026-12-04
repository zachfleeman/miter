"""Focus between two windows of one app (X, Y): each switch puts the keyboard
in the target (a typed key lands there) and the app reports it focused.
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
def front(pid): return [int(x) for x in daemon.wmtool("focused", pid).split()[:2]]
def keys(hl): return re.findall(r"KEY idx=(\d+)", open(hl).read())

daemon.build()
daemon.stop(); assert daemon.start(LOG), "daemon didn't start"
cmd, hl = f"{TMP}/a.cmd", f"{TMP}/a.log"; open(cmd, "w").close()
ids = []
try:
    daemon.ctl("ffm", "off"); daemon.ctl("workspace", 7); time.sleep(0.5)
    subprocess.Popen([f"{HERE}/helper", "2", cmd], stdout=open(hl, "w"), stderr=subprocess.STDOUT)
    wait(lambda: "READY" in open(hl).read(), 5)
    text = open(hl).read()
    pid = int(re.search(r"READY pid=(\d+)", text)[1])
    x, y = [int(w) for w in re.findall(r"WIN idx=\d+ wid=(\d+)", text)]; ids = [x, y]
    wait(lambda: all(re.search(rf"\+ window {w} ", log()) for w in ids), 5)
    for target, label in [(x, "→ X"), (y, "X → Y"), (x, "Y → X"), (y, "X → Y again")]:
        k0 = len(keys(hl))
        daemon.ctl("focus", target); time.sleep(0.5)
        fr = front(pid)
        daemon.wmtool("press", 40, "none"); time.sleep(0.3)
        ks = keys(hl)[k0:]
        idx = "0" if target == x else "1"
        check(f"{label}: the keyboard is in the target", ks[-1:] == [idx] and fr == [pid, target], f"keys {ks}, front {fr}")
finally:
    for w in ids: daemon.ctl("close", w)
    time.sleep(0.8)
    open(cmd, "a").write("stop\n"); time.sleep(0.6)
    daemon.ctl("workspace", 1); daemon.ctl("ffm", "on")
    daemon.restore_user_daemon()

failed = [n for n, ok in results if not ok]
print(f"\n{len(results) - len(failed)}/{len(results)} passed" + (f"; FAILED: {failed}" if failed else ""))
print(f"daemon log: {LOG}")
