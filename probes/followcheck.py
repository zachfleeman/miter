"""The border follows its window's moves in the same frame (BorderFollower): a floating window
that moves itself, and one dragged with the mouse, keep their border on, at most a few ms behind,
read from the WindowServer by this process (`wmtool ringlag`). The same with --border-no-follow,
for comparison. Test windows only, workspace 9. Run under `caffeinate -di`.
"""
import os, re, statistics as st, subprocess, sys, tempfile, time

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

def lags(w, ring, inset, secs, action):
    """Samples while `action` runs: (lags in ms, border alphas at those moments, missed steps)."""
    p = subprocess.Popen([daemon.WM, "ringlag", str(int(secs * 1000)), str(w), str(ring), str(inset)], stdout=subprocess.PIPE, text=True)
    time.sleep(0.1)
    action()
    out, _ = p.communicate()
    got = [l.split() for l in out.splitlines() if l.startswith("LAG")]
    return [float(g[1]) for g in got], [float(g[2]) for g in got], out.count("MISSED")

def summary(l, a, missed):
    if not l: return f"no steps seen ({missed} missed)"
    s = sorted(l)
    return f"{len(l)} steps: median {st.median(s):.2f} ms, p90 {s[int(len(s) * 0.9) - 1]:.2f}, max {s[-1]:.2f}; alpha min {min(a):.2f}; missed {missed}"

def run(follow):
    extra = [] if follow else ["--border-no-follow"]
    daemon.stop(); assert daemon.start(LOG, extra=extra), "daemon didn't start"
    cmd = f"{TMP}/h{int(follow)}.cmd"; open(cmd, "w").close(); hl = f"{TMP}/h{int(follow)}.log"
    subprocess.Popen([f"{HERE}/helper", "1", cmd], stdout=open(hl, "w"), stderr=subprocess.STDOUT)
    wait(lambda: "READY" in open(hl).read(), 5)
    (w,) = [int(x) for x in re.findall(r"WIN idx=\d+ wid=(\d+)", open(hl).read())]
    try:
        wait(lambda: re.search(rf"\+ window {w} ", log()) is not None, 5)
        daemon.ctl("ffm", "off"); daemon.ctl("focus", w); time.sleep(0.3)
        daemon.ctl("float"); time.sleep(1.0)
        ring = wait(lambda: daemon.border_of(w), 2) and daemon.border_of(w)[0]
        inset = 2
        label = "following" if follow else "--border-no-follow"
        # The app moves its own window: 40 steps of 16 ms.
        l, a, m = lags(w, ring, inset, 1.6, lambda: open(cmd, "a").write("glide 0 320 40 16\n"))
        print(f"  {label}, the app moving its window: {summary(l, a, m)}", flush=True)
        if follow:
            check("app moves its window: border lands within 2 ms (median) and stays on",
                  l and st.median(l) < 2 and min(a) > 0.9 and m <= 2, summary(l, a, m))
        time.sleep(0.6)
        # A drag by its title bar.
        f = frame(w)
        x, y = f[0] + f[2] // 2, f[1] + 14
        l, a, m = lags(w, ring, inset, 2.0, lambda: daemon.wmtool("drag", x, y, x - 260, y + 120, 40))
        print(f"  {label}, dragged with the mouse: {summary(l, a, m)}", flush=True)
        if follow:
            check("dragged: border stays on and lands within 2 ms (median)",
                  l and st.median(l) < 2 and min(a) > 0.9, summary(l, a, m))
            time.sleep(0.8)
            check("after the drag: border right around the window, directly above it",
                  wait(lambda: daemon.border_right(w), 2), f"{daemon.border_check()}")
        return l
    finally:
        daemon.ctl("close", w); time.sleep(0.5)
        open(cmd, "a").write("stop\n"); time.sleep(0.4)

try:
    daemon.build()
    run(True)
    run(False)
finally:
    daemon.restore_user_daemon()

failed = [n for n, ok in results if not ok]
print(f"\n{len(results) - len(failed)}/{len(results)} passed" + (f"; FAILED: {failed}" if failed else ""))
print(f"daemon log: {LOG}")
sys.exit(1 if failed else 0)
