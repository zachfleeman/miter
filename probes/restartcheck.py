"""Layout across restarts: a reshaped layout (resized divider, toggled
split, a stack) comes back exactly after miter restarts, and a window closed
while miter was stopped is pruned from it. Test windows only, on the last
display. Run under `caffeinate -di`.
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
def wait(cond, secs=3.0):
    end = time.time() + secs
    while time.time() < end:
        if cond(): return True
        time.sleep(0.1)
    return bool(cond())
def inside(r, d): return r[0] >= d[0] - 2 and r[0] + r[2] <= d[0] + d[2] + 2 and r[1] >= d[1] - 2 and r[1] + r[3] <= d[1] + d[3] + 2

daemon.build()
# The main display (at 0,0), where test workspaces are.
d = next(t for t in (tuple(int(x) for x in l.split()) for l in daemon.wmtool("displays").splitlines()) if t[:2] == (0, 0))
daemon.stop(); assert daemon.start(LOG), "daemon didn't start"
cmd = f"{TMP}/h.cmd"; open(cmd, "w").close()
subprocess.Popen([f"{HERE}/helper", "4", cmd, "--at", f"{d[0] + 100},{d[1] + 150}"],
                 stdout=open(f"{TMP}/h.log", "w"), stderr=subprocess.STDOUT)
wait(lambda: "READY" in open(f"{TMP}/h.log").read(), 5)
ids = [int(x) for x in re.findall(r"WIN idx=\d+ wid=(\d+)", open(f"{TMP}/h.log").read())]
wait(lambda: all(re.search(rf"\+ window {w} ", open(LOG).read()) for w in ids), 5)
time.sleep(0.6)
try:
    daemon.ctl("ffm", "off")
    def restart_and_compare(label):
        before = {w: f for w, f in frames().items() if w in ids}
        daemon.stop(); time.sleep(0.5)
        assert daemon.start(LOG), "daemon didn't restart"
        same = wait(lambda: all(frames().get(w) == before[w] for w in ids), 4)
        after = frames()
        check(f"after a restart: {label}", same, str({w: (before[w], after.get(w)) for w in ids if after.get(w) != before[w]}))
        return before

    # Reshape: resize a divider and flip a split (no stacks yet).
    daemon.ctl("focus", ids[0]); time.sleep(0.3); daemon.ctl("resize", 300, "width"); time.sleep(0.6)
    daemon.ctl("focus", ids[2]); time.sleep(0.3); daemon.ctl("togglesplit"); time.sleep(0.6)
    shaped = restart_and_compare("resized divider and flipped split come back exactly")
    print("  shaped:", shaped)
    check("test windows tiled on the main display, as separate tiles",
          all(inside(shaped[w], d) for w in ids) and len({shaped[w] for w in ids}) == 4)
    check("logged as a restored layout", "restored the layout of" in open(LOG).read())
    daemon.ctl("ffm", "off")
    daemon.ctl("focus", ids[3]); time.sleep(0.3); daemon.ctl("stack"); time.sleep(0.8)
    restart_and_compare("a stack comes back too")
    daemon.ctl("ffm", "off")
    daemon.ctl("focus", ids[3]); time.sleep(0.3); daemon.ctl("stack"); time.sleep(0.8)   # unstack again

    # A window closed while miter is stopped is pruned; the rest re-tile.
    daemon.stop()
    open(cmd, "a").write("close 1\n"); time.sleep(0.6)
    assert daemon.start(LOG), "daemon didn't restart"
    pruned = wait(lambda: "dropped 1 window(s) from the restored layout" in open(LOG).read(), 6)
    time.sleep(0.8)
    fr = frames()
    rest = [w for w in ids if w != ids[1]]
    check("a window closed while stopped is dropped from the restored layout", pruned)
    check("the rest fill the display without gaps left for it",
          # (counting any of the user's windows sharing the display)
          all(inside(fr[w], d) for w in rest)
          and sum(r[2] * r[3] for w, r in fr.items() if (w in rest or w not in ids) and inside(r, d)) > 0.85 * d[2] * d[3],
          str({w: fr.get(w) for w in rest}))

    # A saved tile only counts for the same process: a window whose id matches
    # but whose pid doesn't (ids restart at login) is placed as new.
    import json
    daemon.stop()
    state = os.path.expanduser("~/Library/Application Support/miter/state.json")
    st = json.load(open(state)); victim = ids[0]
    st["windows"][str(victim)]["pid"] = 999999
    json.dump(st, open(state, "w"))
    assert daemon.start(LOG), "daemon didn't restart"
    log_now = lambda: open(LOG).read().rsplit("Miter running", 1)[-1]
    check("a saved tile with another pid isn't reused",
          wait(lambda: "ignored 1 saved tile(s) of processes no longer running" in open(LOG).read()
               and re.search(rf"\+ window {victim} .*tiled", log_now()) is not None, 4))
    time.sleep(0.8)
    fr = frames()
    check("...and that window is still tiled on the display", inside(fr[victim], d), f"{fr.get(victim)}")

    # A learned minimum size survives a restart (no second overflow to relearn it).
    MINW = min(2000, int(d[2] * 0.75))                  # wider than a half tile, narrower than the display
    cmd2 = f"{TMP}/m.cmd"; open(cmd2, "w").close()
    subprocess.Popen([f"{HERE}/helper", "1", cmd2, "--min", f"{MINW}x300", "--at", f"{d[0] + 200},{d[1] + 200}"],
                     stdout=open(f"{TMP}/m.log", "w"), stderr=subprocess.STDOUT)
    wait(lambda: "READY" in open(f"{TMP}/m.log").read(), 5)
    (m,) = [int(x) for x in re.findall(r"WIN idx=\d+ wid=(\d+)", open(f"{TMP}/m.log").read())]
    ids.append(m)
    learned = wait(lambda: re.search(rf"{m} helper won't go below {MINW}", open(LOG).read()) is not None, 5)
    check(f"minimum learned ({MINW} px)", learned)
    time.sleep(0.6)
    mark = len(open(LOG).read())
    daemon.stop(); time.sleep(0.5); assert daemon.start(LOG), "daemon didn't restart"
    time.sleep(1.5)
    relearned = "won't go below" in open(LOG).read()[mark:]
    check("after a restart the minimum is already known (not relearned)", not relearned and frames()[m][2] >= MINW,
          f"width {frames()[m][2]}, relearned {relearned}")
    open(cmd2, "a").write("stop\n")
finally:
    for w in ids: daemon.ctl("close", w)
    time.sleep(0.8); open(cmd, "a").write("stop\n"); time.sleep(0.8)
    daemon.ctl("ffm", "on")
    daemon.restore_user_daemon()

failed = [n for n, ok in results if not ok]
print(f"\n{len(results) - len(failed)}/{len(results)} passed" + (f"; FAILED: {failed}" if failed else ""))
print(f"daemon log: {LOG}")
