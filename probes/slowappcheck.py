"""Startup with a busy app: a window on a hidden workspace whose app doesn't
answer until past the startup grace (15 s, scaled by daemon.GRACE in tests) keeps its
workspace when the app answers. Also: Cmd+Tab reaches Miter's binding (next
workspace) before the system's app switcher. Test windows only.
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

daemon.build()
daemon.stop(); assert daemon.start(LOG, workspace=8), "daemon didn't start"
cmd = f"{TMP}/h.cmd"; open(cmd, "w").close()
w = None
try:
    daemon.ctl("ffm", "off")
    mark = len(log())
    daemon.wmtool("press", 48, "cmd"); time.sleep(0.6)                 # Cmd+Tab
    check("Cmd+Tab reaches Miter (next workspace with windows)", re.search(r"workspace 8 → \d+ ", log()[mark:]) is not None, log()[mark:][-200:])
    daemon.ctl("workspace", 9); time.sleep(0.5)
    subprocess.Popen([f"{HERE}/helper", "1", cmd], stdout=open(f"{TMP}/h.log", "w"), stderr=subprocess.STDOUT)
    wait(lambda: "READY" in open(f"{TMP}/h.log").read(), 5)
    (w,) = [int(x) for x in re.findall(r"WIN idx=\d+ wid=(\d+)", open(f"{TMP}/h.log").read())]
    wait(lambda: re.search(rf"\+ window {w} ", log()) is not None, 5)
    daemon.ctl("workspace", 8); time.sleep(1.0)                          # w hidden on 9; state saved
    daemon.stop()
    open(cmd, "a").write(f"freeze {20 * daemon.GRACE + 1:.1f}\n"); time.sleep(0.5)   # busy past the start-up grace
    assert daemon.start(LOG, workspace=None), "daemon didn't restart"
    t0 = time.time()
    wait(lambda: re.search(rf"\+ window {w} ", log().split("Miter running")[-1]) is not None, 35 * daemon.GRACE + 5)
    tail = log().split("Miter running")[-1]
    m = re.search(rf"\+ window {w} [^\n]*", tail)
    check("busy app: its window was picked up once it answered", m is not None, f"after {time.time() - t0:.0f} s")
    check("...and kept its workspace (9), not the current one", m is not None and "back on hidden workspace 9" in m[0], m[0] if m else "")
finally:
    if w: daemon.ctl("close", w)
    time.sleep(0.8); open(cmd, "a").write("stop\n"); time.sleep(0.6)
    daemon.ctl("workspace", 1); daemon.ctl("ffm", "on")
    daemon.restore_user_daemon()

failed = [n for n, ok in results if not ok]
print(f"\n{len(results) - len(failed)}/{len(results)} passed" + (f"; FAILED: {failed}" if failed else ""))
print(f"daemon log: {LOG}")
