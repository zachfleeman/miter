"""Fullscreen round trip: the fullscreen key puts a tiled test window into
native fullscreen and back, and it returns to the same tile. Test windows
only, on the last display; the fullscreen key is only pressed while the test
app is frontmost. Run under `caffeinate -di`.
"""
import os, re, subprocess, sys, tempfile, time

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
import daemon

TMP = tempfile.mkdtemp(); LOG = f"{TMP}/daemon.log"
results = []
def check(name, ok, detail=""):
    results.append((name, bool(ok))); print(f"  {'PASS' if ok else 'FAIL'}  {name}  {detail}", flush=True)
def frames():
    return {int(l.split()[0]): tuple(int(x) for x in l.split()[3:7]) for l in daemon.wmtool("list").splitlines()}
def frontmost(): return int((daemon.wmtool("focused", 1) or "0").split()[0])
def wait(cond, secs=3.0):
    end = time.time() + secs
    while time.time() < end:
        if cond(): return True
        time.sleep(0.1)
    return bool(cond())

daemon.build()
d = max(tuple(int(x) for x in l.split()) for l in daemon.wmtool("displays").splitlines())
daemon.stop(); assert daemon.start(LOG), "daemon didn't start"
cmd = f"{TMP}/h.cmd"; open(cmd, "w").close()
subprocess.Popen([f"{HERE}/helper", "3", cmd, "--at", f"{d[0] + 100},{d[1] + 150}"],
                 stdout=open(f"{TMP}/h.log", "w"), stderr=subprocess.STDOUT)
wait(lambda: "READY" in open(f"{TMP}/h.log").read(), 5)
hl = open(f"{TMP}/h.log").read()
ids = [int(x) for x in re.findall(r"WIN idx=\d+ wid=(\d+)", hl)]
hpid = int(re.search(r"READY pid=(\d+)", hl)[1])
wait(lambda: all(re.search(rf"\+ window {w} ", open(LOG).read()) for w in ids), 5)
time.sleep(0.6)
try:
    daemon.ctl("ffm", "off")
    before = frames()
    for w in ids:
        daemon.ctl("focus", w); time.sleep(0.5)
        if frontmost() != hpid:
            print(f"  ABORT  frontmost app isn't the test app; not pressing fullscreen"); break
        daemon.ctl("fullscreen")
        went = wait(lambda: re.search(rf"- window {w}\b", open(LOG).read()) is not None, 4)
        time.sleep(1.0)
        if frontmost() != hpid:
            print(f"  ABORT  frontmost app isn't the test app; not pressing fullscreen again"); break
        daemon.ctl("fullscreen")
        back = wait(lambda: len(re.findall(rf"\+ window {w} ", open(LOG).read())) >= 2, 5)
        wait(lambda: all(frames().get(o) == before[o] for o in ids), 3)   # the others reflowed meanwhile
        after = frames()
        check(f"window {ids.index(w)}: fullscreen and back, same tile", went and back and after.get(w) == before[w],
              f"before {before[w]} after {after.get(w)}")
        check(f"window {ids.index(w)}: the others back as they were", all(after.get(o) == before[o] for o in ids if o != w),
              str({o: (before[o], after.get(o)) for o in ids if o != w and after.get(o) != before[o]}))
    # The green button (not Miter's command): the window still comes back to its tile.
    w = ids[1]
    daemon.ctl("focus", w); time.sleep(0.5)
    before = frames()
    mark = len(open(LOG).read())
    daemon.wmtool("greenbutton", hpid, w)
    went = wait(lambda: re.search(rf"- window {w}\b", open(LOG).read()[mark:]) is not None, 4)
    time.sleep(1.2)
    daemon.wmtool("greenbutton", hpid)                      # out again (the fullscreen window's button)
    back = wait(lambda: re.search(rf"\+ window {w} ", open(LOG).read()[mark:]) is not None, 6)
    wait(lambda: all(frames().get(o) == before[o] for o in ids), 3)
    after = frames()
    check("green button: fullscreen and back, same tile", went and back and after.get(w) == before[w],
          f"went {went} back {back}; before {before[w]} after {after.get(w)}")
    check("green button: the others back as they were", all(after.get(o) == before[o] for o in ids if o != w),
          str({o: (before[o], after.get(o)) for o in ids if o != w and after.get(o) != before[o]}))
finally:
    for w in ids: daemon.ctl("close", w)
    time.sleep(0.8); open(cmd, "a").write("stop\n"); time.sleep(0.8)
    daemon.ctl("ffm", "on")
    daemon.restore_user_daemon()

# Each window leaves management twice: going fullscreen, and when closed at
# the end. More means it was dropped while another window was fullscreen.
counts = {w: len(re.findall(rf"- window {w}\b", open(LOG).read())) for w in ids}
check("windows left on the desktop are never dropped meanwhile", all(c <= (3 if w == ids[1] else 2) for w, c in counts.items()), str(counts))

failed = [n for n, ok in results if not ok]
print(f"\n{len(results) - len(failed)}/{len(results)} passed" + (f"; FAILED: {failed}" if failed else ""))
print(f"daemon log: {LOG}")
