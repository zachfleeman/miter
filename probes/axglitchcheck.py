"""AX glitch check: an app whose Accessibility window list goes empty while
its windows stay on screen (what a broken AX tree or a revoked permission
looks like) keeps its windows managed, and miter picks it up again when AX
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
    check("AX back: miter notices on its own (retry)", wait(lambda: "AX is back" in log(), 6))
    m = managed()
    check("both windows still managed after recovery", f" {a} " in m and f" {b} " in m)
    # An app that stops answering altogether: retries don't pile up, its
    # windows stay, and it's picked up again when it answers.
    mark = len(log())
    open(cmd, "a").write("freeze 4\n"); time.sleep(0.3)
    for _ in range(5):
        daemon.ctl("retile"); time.sleep(0.4)
    time.sleep(5)
    tail = log()[mark:]
    check("frozen app: 'not responding' logged once, retries don't pile up",
          tail.count("not responding") == 1, f"{tail.count('not responding')} times")
    m = managed()
    check("frozen app: its windows stay managed", f" {a} " in m and f" {b} " in m)
    check("frozen app: picked up again once it answers", wait(lambda: "AX is back" in log()[mark:], 20))
    # A window that disappears while its app isn't answering (Shapr3D after a
    # close) still leaves the layout.
    daemon.ctl("focus", a); time.sleep(0.5)                # B isn't focused: hiding it moves no focus
    mark1 = len(log())
    open(cmd, "a").write("hide 1\n")
    off = lambda: str(b) not in daemon.wmtool("list")
    wait(off, 2)                                            # hidden on screen first (a real app's hide)
    mark2 = len(log())
    open(cmd, "a").write("freeze 4\n"); time.sleep(0.2)
    daemon.ctl("retile")
    # (Hiding usually makes the app send an AX event, so it's often caught
    # before the freeze; either way it mustn't wait for the app to answer.)
    def dropped_before_thaw():
        t = log()[mark1:]
        i = re.search(rf"- window {b}\b", t)
        j = t.find("AX is back")
        return i is not None and (j < 0 or i.start() < j)
    check("frozen app: a window that left the screen is dropped without waiting for it", wait(dropped_before_thaw, 2.5))
    time.sleep(4)
    daemon.ctl("close", a)
    check("a window that really closes is dropped", wait(lambda: re.search(rf"- window {a}\b", log()) is not None, 3))
    # An app that opens a window and is then busy (Xcode opening a project): the window
    # is tiled soon after it answers again (the first retry comes after 0.25 s).
    mark = len(log()) if "log" in dir() else 0
    open(cmd, "a").write("openbusy 2\n")
    t_end = time.time() + 6
    while time.time() < t_end and "AWAKE" not in open(f"{TMP}/h.log").read(): time.sleep(0.05)
    out = open(f"{TMP}/h.log").read()
    m_open = re.search(r"OPENED wid=(\d+)", out); m_awake = re.search(r"AWAKE t=(\d+)", out)
    nw = int(m_open[1]) if m_open else None
    awake_ns = int(m_awake[1]) if m_awake else None
    got = None
    t_end = time.time() + 4
    while time.time() < t_end and nw and got is None:
        m = re.search(rf"\[([0-9.]+)\] [0-9:.]+ \+ window {nw} ", open(LOG).read())
        if m: got = float(m[1])
        time.sleep(0.05)
    lag = (got - awake_ns / 1e6) if got and awake_ns else None
    check("busy app: its new window is tiled within 0.6 s of the app answering again",
          lag is not None and lag < 600, f"{lag:.0f} ms after it woke" if lag is not None else "not tiled")
    if nw: daemon.ctl("close", nw)
finally:
    for w in (a, b): daemon.ctl("close", w)
    time.sleep(0.8); open(cmd, "a").write("stop\n"); time.sleep(0.8)
    daemon.restore_user_daemon()

failed = [n for n, ok in results if not ok]
print(f"\n{len(results) - len(failed)}/{len(results)} passed" + (f"; FAILED: {failed}" if failed else ""))
print(f"daemon log: {LOG}")
