"""Crash safety: with a floating window and a tile on a hidden workspace (both
parked off-screen), Miter is killed with SIGKILL (no clean-up). A new Miter
must bring both back when that workspace shows: the floating window exactly
where it was. Test windows only, workspaces 8/9. Run under `caffeinate -di`.
"""
import os, re, signal, subprocess, sys, tempfile, time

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
def frames(): return {int(l.split()[0]): tuple(int(x) for x in l.split()[3:7]) for l in daemon.wmtool("list").splitlines()}
def on_screen(r, d): return d[0] <= r[0] and r[0] + r[2] <= d[0] + d[2] and d[1] <= r[1] and r[1] + r[3] <= d[1] + d[3]

daemon.build()
# The main display (at 0,0), where test workspaces are.
d = next(t for t in (tuple(int(x) for x in l.split()) for l in daemon.wmtool("displays").splitlines()) if t[:2] == (0, 0))
daemon.stop(); assert daemon.start(LOG, workspace=9), "daemon didn't start"
cmd = f"{TMP}/h.cmd"; open(cmd, "w").close()
ids = []
try:
    daemon.ctl("ffm", "off")
    subprocess.Popen([f"{HERE}/helper", "2", cmd], stdout=open(f"{TMP}/h.log", "w"), stderr=subprocess.STDOUT)
    wait(lambda: "READY" in open(f"{TMP}/h.log").read(), 5)
    t, f = [int(x) for x in re.findall(r"WIN idx=\d+ wid=(\d+)", open(f"{TMP}/h.log").read())]; ids = [t, f]
    wait(lambda: all(re.search(rf"\+ window {w} ", log()) for w in ids), 5)
    daemon.ctl("focus", f); time.sleep(0.4); daemon.ctl("float"); time.sleep(0.8)
    H = d[3]
    open(cmd, "a").write(f"move 1 {d[0] + 300} {H - 250 - 300}\n"); time.sleep(0.8)   # F somewhere of its own
    f_before = frames()[f]
    daemon.ctl("workspace", 8); time.sleep(1.0)              # both parked
    fr = frames()
    check("setup: both parked off-screen", not on_screen(fr[t], d) and not on_screen(fr[f], d), f"{fr[t]} {fr[f]}")
    pid = int(subprocess.run(["pgrep", "-f", re.escape(daemon.BIN)], capture_output=True, text=True).stdout.split()[0])
    os.kill(pid, signal.SIGKILL); time.sleep(1.0)
    check("Miter killed (no clean-up ran)", not daemon.running() and "bye" not in log())
    assert daemon.start(LOG, workspace=None), "daemon didn't restart"
    time.sleep(1.5)
    daemon.ctl("workspace", 9); time.sleep(1.2)
    fr = frames()
    check("after the crash: the tile is back on screen", on_screen(fr[t], d), f"{fr[t]}")
    check("...and the floating window exactly where it was", fr[f] == f_before, f"{fr[f]} vs {f_before}")
finally:
    for w in ids: daemon.ctl("close", w)
    time.sleep(0.8); open(cmd, "a").write("stop\n"); time.sleep(0.6)
    daemon.ctl("workspace", 1); daemon.ctl("ffm", "on")
    daemon.restore_user_daemon()

failed = [n for n, ok in results if not ok]
print(f"\n{len(results) - len(failed)}/{len(results)} passed" + (f"; FAILED: {failed}" if failed else ""))
print(f"daemon log: {LOG}")
