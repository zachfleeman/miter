"""Native tabs: a tab switch, a new tab or a closed tab replaces the window in the
same tile (AX lists only the selected tab). The other tiles never move, a zoomed
tile stays zoomed, and a tab switch while another app is focused doesn't move
the tile. Test windows only. Run under `caffeinate -di`.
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
def helper(n, tag):
    cmd, hl = f"{TMP}/{tag}.cmd", f"{TMP}/{tag}.log"; open(cmd, "w").close()
    subprocess.Popen([f"{HERE}/helper", str(n), cmd], stdout=open(hl, "w"), stderr=subprocess.STDOUT)
    wait(lambda: "READY" in open(hl).read(), 5)
    return cmd, hl, [int(w) for w in re.findall(r"WIN idx=\d+ wid=(\d+)", open(hl).read())]
def frames(): return {int(l.split()[0]): tuple(int(x) for x in l.split()[3:7]) for l in daemon.wmtool("list").splitlines()}
def tab_wid(hl, idx): m = re.search(rf"TAB idx={idx} wid=(\d+)", open(hl).read()); return int(m[1]) if m else None

daemon.build()
daemon.stop(); assert daemon.start(LOG), "daemon didn't start"
cmds, ids = [], []
try:
    daemon.ctl("ffm", "off"); daemon.ctl("workspace", 7); time.sleep(0.5)
    acmd, ahl, (a0,) = helper(1, "a"); cmds.append(acmd); ids.append(a0)
    bcmd, bhl, (b0, b1) = helper(2, "b"); cmds.append(bcmd); ids += [b0, b1]
    wait(lambda: all(re.search(rf"\+ window {w} ", log()) for w in ids), 5); time.sleep(1.0)
    daemon.ctl("focus", a0); time.sleep(0.6)
    before = frames()
    def others_still(): fr = frames(); return all(fr.get(w) == before[w] for w in (b0, b1))

    mark = len(log())
    open(acmd, "a").write("tab\n")
    wait(lambda: tab_wid(ahl, 1) is not None, 3); a1 = tab_wid(ahl, 1); ids.append(a1); time.sleep(1.0)
    fr = frames()
    check("new tab: swapped into A's tile (not a new tile)", re.search(rf"~ window {a0} → {a1}", log()[mark:]) is not None
          and re.search(rf"\+ window {a1} ", log()[mark:]) is None, log()[mark:][-250:])
    check("...the tab sits where A was", fr.get(a1) == before[a0], f"{fr.get(a1)} vs {before[a0]}")
    check("...the other tiles didn't move", others_still())

    mark = len(log())
    open(acmd, "a").write("selecttab 0\n"); time.sleep(1.0)
    check("switch back to tab 0: swapped back, nothing moved",
          re.search(rf"~ window {a1} → {a0}", log()[mark:]) is not None and frames().get(a0) == before[a0] and others_still(), log()[mark:][-250:])

    daemon.ctl("zoom"); time.sleep(0.8)                       # A (focused) fills the display
    mark = len(log())
    open(acmd, "a").write("selecttab 1\n"); time.sleep(1.0)
    daemon.ctl("dump"); time.sleep(0.3)
    check("zoomed tile: still zoomed after a tab switch", re.search(rf"zoomed: {a1}\b", log()[mark:]) is not None, log()[mark:][-300:])
    daemon.ctl("zoom"); time.sleep(0.8)                       # unzoom
    check("...and unzoomed, everything back in place", others_still() and frames().get(a1) == before[a0])

    daemon.ctl("focus", b0); time.sleep(0.6)                  # another app focused
    mark = len(log())
    open(acmd, "a").write("selecttab 0\n"); time.sleep(1.0)
    check("tab switch while another app is focused: A's tile doesn't move",
          frames().get(a0) == before[a0] and others_still(), f"{frames().get(a0)} vs {before[a0]}")

    mark = len(log())
    daemon.ctl("close", a0); time.sleep(1.2)                  # close the selected tab: tab 1 shows
    check("closing a tab: the remaining tab takes the tile", frames().get(a1) == before[a0] and others_still()
          and re.search(rf"\+ window {a1} ", log()[mark:]) is None, log()[mark:][-250:])
finally:
    for w in ids: daemon.ctl("close", w)
    time.sleep(0.8)
    for c in cmds: open(c, "a").write("stop\n")
    time.sleep(0.6)
    daemon.ctl("workspace", 1); daemon.ctl("ffm", "on")
    daemon.restore_user_daemon()

failed = [n for n, ok in results if not ok]
print(f"\n{len(results) - len(failed)}/{len(results)} passed" + (f"; FAILED: {failed}" if failed else ""))
print(f"daemon log: {LOG}")
