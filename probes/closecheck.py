"""Closing a window keeps you on your workspace: after a close, macOS
activates the app's next window, which may be on a hidden workspace; miter
must not follow it there. And a closed window leaves the layout at once, not
after the AX-glitch grace period. Test windows only (workspace 7, then back
to 1). Run under `caffeinate -di`.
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
def active_workspace():
    daemon.ctl("dump"); time.sleep(0.3)
    # The main display's (listed first in the last dump).
    m = re.search(r"display \d+ \(.*?\)  workspace (\d+)", log().rsplit("focused:", 1)[-1])
    return int(m[1]) if m else None
def wait(cond, secs=3.0):
    end = time.time() + secs
    while time.time() < end:
        if cond(): return True
        time.sleep(0.05)
    return bool(cond())

daemon.build()
daemon.stop(); assert daemon.start(LOG), "daemon didn't start"
cmd = f"{TMP}/h.cmd"; open(cmd, "w").close()
subprocess.Popen([f"{HERE}/helper", "2", cmd], stdout=open(f"{TMP}/h.log", "w"), stderr=subprocess.STDOUT)
wait(lambda: "READY" in open(f"{TMP}/h.log").read(), 5)
a, b = (int(x) for x in re.findall(r"WIN idx=\d+ wid=(\d+)", open(f"{TMP}/h.log").read()))
wait(lambda: all(re.search(rf"\+ window {w} ", log()) for w in (a, b)), 5)
try:
    daemon.ctl("ffm", "off")
    daemon.ctl("focus", b); time.sleep(0.4)
    daemon.ctl("move", 7); time.sleep(0.8)              # B to workspace 7, and follow it
    check("on workspace 7 with B", active_workspace() == 7)
    mark = len(log())
    t0 = time.time()
    daemon.ctl("close", b)
    gone = wait(lambda: re.search(rf"- window {b}\b", log()[mark:]) is not None, 3)
    took = time.time() - t0
    time.sleep(1.2)
    tail = log()[mark:]
    check("closed window leaves the layout promptly", gone and took < 0.5, f"{took * 1000:.0f} ms")
    check("not mistaken for an AX glitch", "AX didn't list" not in tail)
    check("still on workspace 7 after the close (A, on hidden workspace 1, didn't pull us there)",
          active_workspace() == 7, " | ".join(l.strip() for l in tail.splitlines() if "workspace" in l or "close" in l)[:300])

    # An app that "closes" a window by hiding it (Shapr3D): no AX destroyed
    # event, but the neighbour must still take the space.
    daemon.ctl("workspace", 9); time.sleep(0.5)
    open(cmd, "a").write("stop\n"); time.sleep(0.8)
    cmd2 = f"{TMP}/h2.cmd"; open(cmd2, "w").close()
    subprocess.Popen([f"{HERE}/helper", "2", cmd2], stdout=open(f"{TMP}/h2.log", "w"), stderr=subprocess.STDOUT)
    wait(lambda: "READY" in open(f"{TMP}/h2.log").read(), 5)
    c, e = (int(x) for x in re.findall(r"WIN idx=\d+ wid=(\d+)", open(f"{TMP}/h2.log").read()))
    wait(lambda: all(re.search(rf"\+ window {w} ", log()) for w in (c, e)), 5)
    daemon.ctl("focus", c); time.sleep(0.4); daemon.ctl("move", 6); time.sleep(0.5)
    daemon.ctl("focus", e); time.sleep(0.4); daemon.ctl("move", 6); time.sleep(0.8)   # both on 6, together
    frames = lambda: {int(l.split()[0]): tuple(int(x) for x in l.split()[3:7]) for l in daemon.wmtool("list").splitlines()}
    split = frames()[e]
    daemon.ctl("focus", c); time.sleep(0.4)
    open(cmd2, "a").write("hide 0\n")                    # C "closed" by hiding
    dropped = wait(lambda: re.search(rf"- window {c}\b", log()) is not None, 3)
    grew = wait(lambda: frames()[e][2] * frames()[e][3] > split[2] * split[3] * 1.5, 3)
    check("a window hidden on close (no AX event) leaves the layout", dropped)
    check("...and its neighbour takes the space", grew, f"{split} → {frames().get(e)}")
    open(cmd2, "a").write("show 0\n")                    # ...and "reopened" by showing it again
    back = wait(lambda: len(re.findall(rf"\+ window {c} ", log())) >= 2, 3)
    check("a hidden window shown again (no AX event) is managed again", back)
    shared = wait(lambda: frames().get(c) and frames()[e][2] * frames()[e][3] < split[2] * split[3] * 1.5, 3)
    check("...and shares the workspace with its neighbour again", shared, f"C {frames().get(c)}, E {frames().get(e)}")
    # Bear: the saved placement from before a restart doesn't pull a window
    # that was closed (hidden) and reopened back to its old workspace.
    daemon.ctl("close", e); time.sleep(0.5)                  # C alone on workspace 6
    daemon.stop(); assert daemon.start(LOG), "daemon didn't restart"   # saved: C on 6
    wait(lambda: len(re.findall(rf"\+ window {c} ", log())) >= 3, 5)
    daemon.ctl("ffm", "off")
    daemon.ctl("workspace", 6); time.sleep(0.5)
    open(cmd2, "a").write("hide 0\n")
    wait(lambda: len(re.findall(rf"- window {c}\b", log())) >= 2, 3)
    daemon.ctl("workspace", 10); time.sleep(0.5)
    mark = len(log())
    open(cmd2, "a").write("show 0\n")
    back = wait(lambda: re.search(rf"\+ window {c} ", log()[mark:]) is not None, 3)
    line = next((l for l in log()[mark:].splitlines() if f"+ window {c} " in l), "")
    check("reopened after a restart: lands on the current workspace (10), not its saved one (6)",
          back and "hidden workspace" not in line and active_workspace() == 10, line.strip())
    # ...and the same when miter restarts while the window is closed (hidden):
    # once startup is over, its saved placement no longer applies.
    daemon.ctl("move", 6); time.sleep(0.5)
    daemon.stop(); assert daemon.start(LOG), "daemon didn't restart"     # saved: C on 6
    wait(lambda: log().count(f"+ window {c} ") >= 4, 5)
    daemon.ctl("ffm", "off"); daemon.ctl("workspace", 6); time.sleep(0.5)
    open(cmd2, "a").write("hide 0\n"); time.sleep(1)
    daemon.stop(); assert daemon.start(LOG), "daemon didn't restart"     # C hidden while it starts
    daemon.ctl("ffm", "off")
    time.sleep(15 * daemon.GRACE + 1)                                     # past the start-up grace
    daemon.ctl("workspace", 10); time.sleep(0.5)
    mark = len(log())
    open(cmd2, "a").write("show 0\n")
    back = wait(lambda: re.search(rf"\+ window {c} ", log()[mark:]) is not None, 3)
    line = next((l for l in log()[mark:].splitlines() if f"+ window {c} " in l), "")
    check("closed while miter restarted, reopened later: lands on the current workspace",
          back and "hidden workspace" not in line and active_workspace() == 10, line.strip())
    daemon.ctl("close", c); time.sleep(0.5)
    open(cmd2, "a").write("stop\n")
finally:
    for w in (a, b): daemon.ctl("close", w)
    time.sleep(0.8); open(cmd, "a").write("stop\n"); time.sleep(0.8)
    daemon.ctl("workspace", 1); time.sleep(0.4)
    daemon.ctl("ffm", "on")
    daemon.restore_user_daemon()

failed = [n for n, ok in results if not ok]
print(f"\n{len(results) - len(failed)}/{len(results)} passed" + (f"; FAILED: {failed}" if failed else ""))
print(f"daemon log: {LOG}")
