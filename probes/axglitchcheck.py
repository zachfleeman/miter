"""AX glitch check: an app whose Accessibility window list goes empty while
its windows stay on screen (what a broken AX tree or a revoked permission
looks like) keeps its windows managed, and macwm picks it up again when AX
comes back. A window that really closes is still dropped. Test windows only,
on the last display. Run under `caffeinate -di`.
"""
import os, re, sys, tempfile, time

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
import daemon

TMP = tempfile.mkdtemp(); LOG = f"{TMP}/daemon.log"
results = []
def check(name, ok, detail=""):
    results.append((name, bool(ok))); print(f"  {'PASS' if ok else 'FAIL'}  {name}  {detail}", flush=True)
def log(): return open(LOG).read()
def managed():
    daemon.ctl("dump"); time.sleep(0.3)
    return log().rsplit("focused:", 1)[-1]
def wait(cond, secs=3.0):
    end = time.time() + secs
    while time.time() < end:
        if cond(): return True
        time.sleep(0.1)
    return bool(cond())

daemon.build()
displays = [tuple(int(x) for x in l.split()) for l in daemon.wmtool("displays").splitlines()]
d = max(displays)                       # the rightmost display
daemon.stop(); assert daemon.start(LOG), "daemon didn't start"
cmd = f"{TMP}/h.cmd"; open(cmd, "w").close()
import subprocess
subprocess.Popen([f"{HERE}/helper", "2", cmd, "--at", f"{d[0] + 100},{d[1] + 150}"],
                 stdout=open(f"{TMP}/h.log", "w"), stderr=subprocess.STDOUT)
wait(lambda: "READY" in open(f"{TMP}/h.log").read(), 5)
a, b = (int(x) for x in re.findall(r"WIN idx=\d+ wid=(\d+)", open(f"{TMP}/h.log").read()))
try:
    check("both test windows managed", wait(lambda: all(re.search(rf"\+ window {w} ", log()) for w in (a, b)), 5))
    open(cmd, "a").write("axhide\n"); time.sleep(0.3)
    daemon.ctl("retile"); time.sleep(1.0)
    m = managed()
    check("AX list empty, windows on screen: still managed", f" {a} " in m and f" {b} " in m)
    check("logged as an AX glitch, not as closed windows",
          "AX didn't list" in log() and not re.search(rf"- window ({a}|{b})\b", log()))
    open(cmd, "a").write("axshow\n")
    check("AX back: macwm notices on its own (retry)", wait(lambda: "AX is back" in log(), 6))
    m = managed()
    check("both windows still managed after recovery", f" {a} " in m and f" {b} " in m)
    daemon.ctl("close", a)
    check("a window that really closes is dropped", wait(lambda: re.search(rf"- window {a}\b", log()) is not None, 3))
finally:
    for w in (a, b): daemon.ctl("close", w)
    time.sleep(0.8); open(cmd, "a").write("stop\n"); time.sleep(0.8)
    daemon.restore_user_daemon()

failed = [n for n, ok in results if not ok]
print(f"\n{len(results) - len(failed)}/{len(results)} passed" + (f"; FAILED: {failed}" if failed else ""))
print(f"daemon log: {LOG}")
