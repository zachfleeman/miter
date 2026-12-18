"""Inactive borders (settings.border.inactive_enabled): every showing window
but the focused one gets one, around its own frame and directly above it in
the window order (so a floating window in front covers it); they follow
focus, go with the workspace, and go when turned off. The order is read by
this process; no screen capture. Test windows only.
Run under `caffeinate -di`.
"""
import os, re, subprocess, sys, tempfile, time

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
import daemon

TMP = tempfile.mkdtemp(); LOG = f"{TMP}/daemon.log"
CONF = f"{TMP}/test-config.toml"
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
    return cmd, [int(w) for w in re.findall(r"WIN idx=\d+ wid=(\d+)", open(hl).read())]
def frames(): return {int(l.split()[0]): tuple(int(x) for x in l.split()[3:7]) for l in daemon.wmtool("list").splitlines()}
def inactive():
    """{wid: (frame, holes, drawn_in, cut_out)} from dump."""
    daemon.ctl("dump"); time.sleep(0.3)
    lines = [l for l in log().splitlines() if l.startswith("inactive borders:") or l.startswith("focused:")]
    last = lines[-1] if lines and lines[-1].startswith("inactive") else ""
    out = {}
    for part in last[len("inactive borders: "):].split(" | ") if last else []:
        m = re.match(r"(\d+) around (-?\d+),(-?\d+) (\d+)x(\d+) holes \[(.*?)\] .*drawn inside holes (\d+), cut outside holes (\d+)", part)
        if m:
            holes = [tuple(int(v) for v in re.split(r"[ ,x]", h.strip())) for h in m[6].split(";") if h.strip()]
            out[int(m[1])] = (tuple(int(v) for v in m.group(2, 3, 4, 5)), holes, int(m[7]), int(m[8]))
    return out
def miter_pid(): return int(subprocess.run(["pgrep", "-f", re.escape(daemon.BIN)], capture_output=True, text=True).stdout.split()[0])
def border_windows(): return [l for l in daemon.wmtool("owned", miter_pid()).splitlines() if l.split()[1] == "0" and float(l.split()[2]) > 0]   # layer 3 has the parking cover

daemon.build()
daemon.stop(); assert daemon.start(LOG), "daemon didn't start"
daemon.ctl("set", "settings.border", "inactive_enabled", "true"); time.sleep(0.6)
cmds, ids = [], []
try:
    H = int(daemon.wmtool("displays").split()[3])
    daemon.ctl("ffm", "off"); daemon.ctl("workspace", 7); time.sleep(0.5)
    acmd, (a, b, c) = helper(3, "a"); cmds.append(acmd); ids += [a, b, c]
    fcmd, (f,) = helper(1, "f"); cmds.append(fcmd); ids.append(f)
    wait(lambda: all(re.search(rf"\+ window {w} ", log()) for w in ids), 5)
    daemon.ctl("focus", f); time.sleep(0.4); daemon.ctl("float"); time.sleep(1.0)
    fr = frames()
    tb = fr[b]
    open(fcmd, "a").write(f"move 0 {tb[0] - 120} {H - (tb[1] + 100) - 352}\n"); time.sleep(0.8)   # F over B's left edge
    daemon.ctl("focus", a); time.sleep(1.2)
    open(fcmd, "a").write("front 0\n"); time.sleep(0.8)      # F's app brings it forward, no event
    fr = frames(); ib = inactive()
    check("every showing window but the focused one has an inactive border", set(ib) == {b, c, f}, f"{sorted(ib)}")
    check("...each around its own frame", all(ib[w][0] == fr[w] for w in ib), f"{ {w: (ib[w][0], fr[w]) for w in ib} }")
    st = daemon.stack(); o = [w for w, _, _, _ in st]
    rings = {w: daemon.border_of(w, st) for w in (b, c, f)}
    check("...and directly above it in the window order", all(r and r[1] == 0 for r in rings.values()), f"{rings}")
    check("F, brought in front of B with no event, is in front of B's border",
          o.index(f) < o.index(b) and rings[b] and o.index(f) < o.index(rings[b][0]), f"{[w for w in o if w in (f, b) or (rings[b] and w == rings[b][0])]}")
    check("the focused window's border is directly above it too", daemon.border_right(a), f"{daemon.border_of(a)}, {daemon.border_check()}")
    check("one border window each, plus the focused one", len(border_windows()) == 1 + len(ib), f"{len(border_windows())}")
    daemon.ctl("focus", b); time.sleep(1.2)
    ib = inactive()
    check("focus moves: B loses its inactive border, A gets one", b not in ib and a in ib, f"{sorted(ib)}")
    st = daemon.stack(); rings = {w: daemon.border_of(w, st) for w in (a, b, c, f)}
    check("...every border directly above its window again", all(r and r[1] == 0 for r in rings.values()), f"{rings}")
    daemon.ctl("workspace", 6); time.sleep(1.0)
    check("another workspace: no inactive borders", inactive() == {} and len(border_windows()) <= 1, f"{border_windows()}")
    daemon.ctl("workspace", 7); time.sleep(1.2)
    check("back: they're back", len(inactive()) == 3)
    daemon.ctl("set", "settings.border", "inactive_enabled", "false"); time.sleep(1.0)
    check("turned off: only the focused window's border window is left", inactive() == {} and len(border_windows()) == 1, f"{border_windows()}")
finally:
    for w in ids: daemon.ctl("close", w)
    time.sleep(0.8)
    for c_ in cmds: open(c_, "a").write("stop\n")
    time.sleep(0.6)
    daemon.ctl("workspace", 1)
    daemon.restore_user_daemon()

failed = [n for n, ok in results if not ok]
print(f"\n{len(results) - len(failed)}/{len(results)} passed" + (f"; FAILED: {failed}" if failed else ""))
print(f"daemon log: {LOG}")
