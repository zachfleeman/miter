"""A busy app's window on a workspace switch: the app doesn't answer, so the window stays in
full view on a hidden workspace for a while (Bambu Studio, 2026-12-18); it's parked once the app
answers (the move goes through then, after 5 s or 12 s of not answering alike). Test windows
only, workspaces 8 and 9. Run under `caffeinate -di`.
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
def frame(w):
    for l in daemon.wmtool("list").splitlines():
        if l.split()[0] == str(w): return tuple(int(x) for x in l.split()[3:7])
main = next(t for t in (tuple(int(x) for x in l.split()) for l in daemon.wmtool("displays").splitlines()) if t[:2] == (0, 0))
def showing(r):
    """How much of `r` is on the main display, in px of width."""
    return 0 if r is None else max(0, min(r[0] + r[2], main[0] + main[2]) - max(r[0], main[0]))

daemon.build()
daemon.stop(); assert daemon.start(LOG, workspace=9), "daemon didn't start"
cmd = f"{TMP}/h.cmd"; open(cmd, "w").close()
w = None
try:
    daemon.ctl("ffm", "off")
    subprocess.Popen([f"{HERE}/helper", "1", cmd], stdout=open(f"{TMP}/h.log", "w"), stderr=subprocess.STDOUT)
    wait(lambda: "READY" in open(f"{TMP}/h.log").read(), 5)
    (w,) = [int(x) for x in re.findall(r"WIN idx=\d+ wid=(\d+)", open(f"{TMP}/h.log").read())]
    wait(lambda: re.search(rf"\+ window {w} ", log()) is not None, 5)
    time.sleep(0.8)
    check("setup: the window tiled on workspace 9", showing(frame(w)) > 500, f"{frame(w)}")
    open(cmd, "a").write("freeze 5\n"); time.sleep(0.4)            # the app stops answering
    mark = len(log())
    in_space = "hiding: in a Space of ours" in subprocess.run([daemon.BIN, "ctl", "dump"], capture_output=True, text=True).stdout
    daemon.ctl("workspace", 8); time.sleep(1.5)
    if in_space:
        # Hidden in Miter's Space: no AX write, so a busy app doesn't hold it on screen.
        check("switched away while the app was busy: hidden at once all the same (hide_in_space)", showing(frame(w)) <= 2, f"{frame(w)}")
    else:
        check("switched away while the app was busy: still on screen or already hidden", showing(frame(w)) > 500 or showing(frame(w)) <= 2, f"{frame(w)}")
    ok = wait(lambda: showing(frame(w)) <= 2, 14)                   # thawed at 5 s
    check("once the app answers, it's hidden/parked after all", ok, f"{frame(w)}; {re.findall(r'(?:parking|app-hide) .*', log()[mark:])[:3]}")
    daemon.ctl("workspace", 9); time.sleep(0.8)
    check("back on its workspace: it shows again", showing(frame(w)) > 500, f"{frame(w)}")
finally:
    if w: daemon.ctl("close", w)
    time.sleep(0.6)
    open(cmd, "a").write("stop\n"); time.sleep(0.5)
    daemon.restore_user_daemon()

failed = [n for n, ok in results if not ok]
print(f"\n{len(results) - len(failed)}/{len(results)} passed" + (f"; FAILED: {failed}" if failed else ""))
print(f"daemon log: {LOG}")
sys.exit(1 if failed else 0)
