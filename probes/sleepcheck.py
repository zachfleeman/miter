"""Sleep and the lock screen: while the screen is asleep the WindowServer's
on-screen list can't be trusted, so windows missing from it must stay managed;
after waking Miter looks again and drops only windows that really went away.
Sleep is simulated (`ctl simulate-sleep` / `simulate-wake`, the same path the
real notifications take); the test hook also empties the on-screen list,
as a real sleep does, and the app's AX window list is emptied too. Test windows only. Run under `caffeinate -di`.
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
def managed(w): return re.search(rf"\+ window {w} ", log()) is not None and re.search(rf"- window {w}\b", log()) is None

daemon.build()
daemon.stop(); assert daemon.start(LOG), "daemon didn't start"
cmd, hl = f"{TMP}/a.cmd", f"{TMP}/a.log"; open(cmd, "w").close()
ids = []
try:
    daemon.ctl("ffm", "off"); daemon.ctl("workspace", 7); time.sleep(0.5)
    subprocess.Popen([f"{HERE}/helper", "3", cmd], stdout=open(hl, "w"), stderr=subprocess.STDOUT)
    wait(lambda: "READY" in open(hl).read(), 5)
    a, b, c = [int(w) for w in re.findall(r"WIN idx=\d+ wid=(\d+)", open(hl).read())]; ids = [a, b, c]
    check("setup: three windows tiled", wait(lambda: all(managed(w) for w in ids), 5))
    def removed(w, since=0): return re.search(rf"- window {w}\b", log()[since:]) is not None
    daemon.ctl("simulate-sleep"); time.sleep(0.3)        # the on-screen list empties, as in a real sleep
    open(cmd, "a").write("axhide\n"); time.sleep(0.3)    # ...and the app's AX window list comes back empty
    open(cmd, "a").write("close 2\n")                    # a real close: makes Miter rescan the app
    time.sleep(1.5)
    check("asleep: windows missing from the screen and the app's list stay managed",
          managed(a) and managed(b), "\n" + "\n".join(log().splitlines()[-6:]))
    open(cmd, "a").write("axshow\n"); time.sleep(0.3)
    mark = len(log())
    daemon.ctl("simulate-wake")
    check("awake: Miter looks again", wait(lambda: "screen back: rescanning" in log()[mark:], 6))
    time.sleep(0.8)
    check("awake: the windows are still managed", managed(a) and managed(b), log()[mark:][-400:])
    check("asleep: the window that really closed was removed, with the reason", re.search(rf"- window {c} \(.+\)", log()) is not None)
    # Waking at the lock screen (macOS sends DidWake before the unlock): nothing may be
    # removed until it's unlocked, and nothing re-added as new afterwards.
    daemon.ctl("simulate-lock"); time.sleep(0.3)
    open(cmd, "a").write("axhide\n"); time.sleep(0.3)    # at the lock screen AX lists nothing
    mark = len(log())
    daemon.ctl("simulate-wake")                           # still locked
    time.sleep(1.0)
    daemon.ctl("retile")      # every app rescanned with AX and the WindowServer listing nothing (2026-12-18)
    time.sleep(3.5)                                       # past the 3.2 s rescan
    check("woken but still locked: no window removed", re.search(r"- window ", log()[mark:]) is None, log()[mark:][-300:])
    open(cmd, "a").write("axshow\n"); time.sleep(0.3)
    daemon.ctl("simulate-unlock")
    time.sleep(4.0)
    check("unlocked: the windows are the same ones (none re-added as new)",
          re.search(rf"\+ window ({a}|{b}) ", log()[mark:]) is None and managed(a) and managed(b), log()[mark:][-300:])
finally:
    for w in ids: daemon.ctl("close", w)
    time.sleep(0.8)
    open(cmd, "a").write("stop\n"); time.sleep(0.6)
    daemon.ctl("workspace", 1); daemon.ctl("ffm", "on")
    daemon.restore_user_daemon()

failed = [n for n, ok in results if not ok]
print(f"\n{len(results) - len(failed)}/{len(results)} passed" + (f"; FAILED: {failed}" if failed else ""))
print(f"daemon log: {LOG}")
