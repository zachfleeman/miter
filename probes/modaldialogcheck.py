"""Dialogs at the modal panel level (wxWidgets apps such as Bambu Studio show
them there) are managed as soon as they show: floating, kept while showing,
parked with their workspace and back after. Test windows only, workspaces 8/9.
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
PID = None
def frames():   # every level (list shows only normal-level windows): "wid layer alpha x y w h"
    return {int(l.split()[0]): tuple(int(float(x)) for x in l.split()[3:7]) for l in daemon.wmtool("owned", PID).splitlines() if l.strip()}

daemon.build()
d = max(tuple(int(x) for x in l.split()) for l in daemon.wmtool("displays").splitlines())
def on_screen(r): return d[0] <= r[0] < d[0] + d[2] and d[1] <= r[1] < d[1] + d[3] and r[0] + r[2] <= d[0] + d[2] + 1
daemon.stop(); assert daemon.start(LOG, workspace=8), "daemon didn't start"
cmd, hl = f"{TMP}/h.cmd", f"{TMP}/h.log"; open(cmd, "w").close()
ids = []
try:
    daemon.ctl("ffm", "off")
    subprocess.Popen([f"{HERE}/helper", "1", cmd], stdout=open(hl, "w"), stderr=subprocess.STDOUT)
    wait(lambda: "READY" in open(hl).read(), 5)
    ids += [int(x) for x in re.findall(r"WIN idx=\d+ wid=(\d+)", open(hl).read())]
    PID = int(re.search(r"READY pid=(\d+)", open(hl).read())[1])
    wait(lambda: re.search(rf"\+ window {ids[0]} ", log()) is not None, 5)
    open(cmd, "a").write("leveldialog 8\n")
    wait(lambda: "DIALOG" in open(hl).read(), 3)
    dlg = int(re.search(r"DIALOG idx=\d+ wid=(\d+)", open(hl).read())[1]); ids.append(dlg)
    t0 = time.time()
    picked = wait(lambda: re.search(rf"\+ window {dlg} helper floating", log()) is not None, 3)
    check("modal-level dialog: managed (floating) as it shows", picked, f"{time.time() - t0:.1f} s; " + log()[-200:].replace("\n", " | "))
    time.sleep(1.5)
    check("...and kept while showing (not 'left the screen')", re.search(rf"- window {dlg} ", log()) is None)
    before = frames().get(dlg)
    daemon.ctl("workspace", 9); time.sleep(0.8)
    # Parked at a corner, or (hide_in_space) not on screen at all.
    check("...parked with its workspace", before and (dlg not in frames() or not on_screen(frames()[dlg])), f"{frames().get(dlg)}")
    daemon.ctl("workspace", 8); time.sleep(0.8)
    check("...and back where it was", frames().get(dlg) == before, f"{frames().get(dlg)} vs {before}")
finally:
    for w in ids: daemon.ctl("close", w)
    time.sleep(0.6); open(cmd, "a").write("stop\n"); time.sleep(0.5)
    daemon.ctl("workspace", 1); daemon.ctl("ffm", "on")
    daemon.restore_user_daemon()

failed = [n for n, ok in results if not ok]
print(f"\n{len(results) - len(failed)}/{len(results)} passed" + (f"; FAILED: {failed}" if failed else ""))
print(f"daemon log: {LOG}")
