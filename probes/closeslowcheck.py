"""Closing windows of apps that don't just close them. (1) An app that hides its window on
close and stays running (Shapr3D): Miter must not focus that window again when macOS hands
focus to another app, or it comes straight back. (2) An app that is busy for a while before
its window goes (Bambu Studio), and (3) one that keeps it open (a "save changes?" question):
the border goes when the close is asked for, and comes back if the window is still there a
second later. Test windows only, on workspaces 6-8. Run under `caffeinate -di`.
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
        time.sleep(0.05)
    return bool(cond())
def on_screen(): return {int(l.split()[0]) for l in daemon.wmtool("list").splitlines()}
def active_workspace():
    daemon.ctl("dump"); time.sleep(0.3)
    # The main display's (listed first in the last dump).
    m = re.search(r"display \d+ \(.*?\)  workspace (\d+)", log().rsplit("focused:", 1)[-1])
    return int(m[1]) if m else None
def border_visible(wid):
    """Is Miter's border around `wid` on screen and not transparent? None: the window is gone."""
    out = daemon.wmtool("stack")
    st = [(int(p[0]), p[2], int(p[3]), tuple(map(int, p[4:8]))) for p in map(str.split, out.splitlines())]
    alpha = {int(p[0]): float(p[8]) for p in map(str.split, out.splitlines())}
    if wid not in alpha: return None
    b = daemon.border_of(wid, st)
    return b is not None and alpha[b[0]] > 0.05
helpers = []
def helper(*flags):
    n = len(helpers)
    cmd = f"{TMP}/h{n}.cmd"; out = f"{TMP}/h{n}.log"; open(cmd, "w").close()
    subprocess.Popen([f"{HERE}/helper", "1", cmd, *map(str, flags)], stdout=open(out, "w"), stderr=subprocess.STDOUT)
    wait(lambda: "READY" in open(out).read(), 5)
    text = open(out).read()
    wid = int(re.search(r"WIN idx=0 wid=(\d+)", text)[1]); pid = int(re.search(r"READY pid=(\d+)", text)[1])
    wait(lambda: re.search(rf"\+ window {wid} ", log()) is not None, 5)
    helpers.append(cmd)
    return wid, pid

daemon.build()
daemon.stop(); assert daemon.start(LOG), "daemon didn't start"
try:
    daemon.ctl("ffm", "off")
    # 1. Hidden on close, with another app's window on a hidden workspace taking focus after.
    a, apid = helper(); time.sleep(0.3)
    daemon.ctl("focus", a); time.sleep(0.3); daemon.ctl("move", 6); time.sleep(0.6)      # A on 6, shown
    daemon.ctl("workspace", 7); time.sleep(0.5)
    h, hpid = helper("--close-hides", "--yield-to", apid); time.sleep(0.4)
    daemon.ctl("focus", h); time.sleep(0.5)
    check("setup: the window to close is alone on workspace 7, another app's is on hidden workspace 6",
          h in on_screen() and active_workspace() == 7)
    mark = len(log())
    daemon.ctl("close", h)                             # the helper hides it and hands focus to A's app
    time.sleep(1.8)
    new = log()[mark:]
    check("a window hidden by its close button stays closed (not focused again)", h not in on_screen(),
          " | ".join(l.split("] ", 1)[-1][13:90] for l in new.splitlines() if "window" in l or "close" in l or "focus" in l)[:500])
    check("...and has left the layout", re.search(rf"- window {h}\b", new) is not None and not re.search(rf"\+ window {h} ", new.rsplit(f"- window {h}", 1)[-1]))
    check("...and Miter stayed on workspace 7", active_workspace() == 7)

    # 2. Busy for 700 ms before the window goes: the border doesn't wait for it.
    daemon.ctl("workspace", 8); time.sleep(0.5)
    s, _ = helper("--close-slow", "700"); time.sleep(0.4)
    daemon.ctl("focus", s); time.sleep(0.6)
    had = border_visible(s)
    t0 = time.time(); daemon.ctl("close", s)
    gone_at = None
    while time.time() - t0 < 1.5:
        seen = border_visible(s)
        if seen is None: break
        gone_at = None if seen else (gone_at or time.time() - t0)
    check("slow to close: the border goes when the close is asked for, not when the window does",
          had and gone_at is not None and gone_at < 0.35, f"border there before: {had}; gone {gone_at and round(gone_at * 1000)} ms after the ask (the window took ~700)")
    check("...and the window leaves the layout when it closes", wait(lambda: re.search(rf"- window {s}\b", log()) is not None, 3))

    # 3. Asked to close and still there (a question to the user): the border comes back.
    q, _ = helper("--close-asks"); time.sleep(0.4)
    daemon.ctl("focus", q); time.sleep(0.6)
    daemon.ctl("close", q); time.sleep(0.3)
    hidden = border_visible(q) is False
    back = wait(lambda: border_visible(q) and daemon.border_right(q), 2.5)
    check("still open a second after the ask: the border is back around it", hidden and back, f"hidden at 0.3 s: {hidden}; back: {back}")
finally:
    for c in helpers: open(c, "a").write("stop\n")
    time.sleep(1.2)
    daemon.ctl("workspace", 1); daemon.ctl("ffm", "on")
    daemon.restore_user_daemon()

failed = [n for n, ok in results if not ok]
print(f"\n{len(results) - len(failed)}/{len(results)} passed" + (f"; FAILED: {failed}" if failed else ""))
print(f"daemon log: {LOG}")
