"""Starting while a fullscreen app's Space is showing: the desktop's windows aren't listed
then (they're on another Space). A Miter restarted there keeps the saved layout and has the
desktop's windows, and the fullscreen one, in their tiles when the desktop is back; and it
knows which Space is the desktop afterwards (going fullscreen again drops nothing). Test
windows only; the test window is made fullscreen with its green button. Takes ~2.5 minutes.
Run under `caffeinate -di`.
"""
import json, os, re, subprocess, sys, tempfile, time

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
import daemon

TMP = tempfile.mkdtemp(); LOG = f"{TMP}/daemon.log"
STATE = os.path.expanduser("~/Library/Application Support/miter/state.json")
HOLD = int(os.environ.get("AWAY_SECONDS", str(int(75 * daemon.GRACE) + 5)))   # past the 60 s (scaled) saved places are kept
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
def frontmost(): return int((daemon.wmtool("focused", 1) or "0").split()[0])
def space(): return tuple(int(x) for x in daemon.wmtool("space").split())
def tiles(mine):
    """Miter's showing tiles among the test's windows: {wid: frame}."""
    d = subprocess.run([daemon.BIN, "ctl", "dump"], capture_output=True, text=True, timeout=6).stdout
    return {int(m[1]): tuple(map(int, m.groups()[1:])) for m in re.finditer(r"(?m)^\s+(\d+) \S.*?\((-?\d+),(-?\d+) (\d+)x(\d+)\)", d) if int(m[1]) in mine}
def saved(mine): return {k: v for k, v in json.load(open(STATE)).get("windows", {}).items() if int(k) in mine}

daemon.build()
daemon.stop(); assert daemon.start(LOG), "daemon didn't start"
cmd = f"{TMP}/h.cmd"; open(cmd, "w").close()
subprocess.Popen([f"{HERE}/helper", "3", cmd], stdout=open(f"{TMP}/h.log", "w"), stderr=subprocess.STDOUT)
wait(lambda: "READY" in open(f"{TMP}/h.log").read(), 5)
hl = open(f"{TMP}/h.log").read()
ids = [int(x) for x in re.findall(r"WIN idx=\d+ wid=(\d+)", hl)]
hpid = int(re.search(r"READY pid=(\d+)", hl)[1])
wait(lambda: all(re.search(rf"\+ window {w} ", log()) for w in ids), 5); time.sleep(0.6)
full = False
try:
    daemon.ctl("ffm", "off")
    a, b, c = ids
    desk = space()
    daemon.ctl("focus", b); time.sleep(0.3); daemon.ctl("resize", 140, "height"); time.sleep(0.3)
    daemon.ctl("focus", c); time.sleep(0.3); daemon.ctl("resize", 120, "width"); time.sleep(0.8)
    orig = tiles(set(ids))                             # three uneven tiles, before any fullscreen
    daemon.ctl("focus", c); time.sleep(0.5)
    assert frontmost() == hpid, "the test app isn't frontmost; not pressing its green button"
    daemon.wmtool("greenbutton", hpid, c); full = True
    went = wait(lambda: re.search(rf"- window {c}\b", log()) is not None, 4)
    time.sleep(1.5)
    there = space()
    rest = {a, b}
    before = tiles(rest); time.sleep(0.8); state0 = saved(rest)
    sizes = {f[2:] for f in orig.values()}
    check("setup: three tiles of different sizes; one goes fullscreen on its own Space, two stay on the desktop",
          went and there[0] != desk[0] and there[1] != 0 and len(before) == 2 and len(state0) == 2 and len(sizes) == 3,
          f"desktop Space {desk}, now {there}; tiles {orig}, then {before}")

    # Restarted while the fullscreen Space is showing.
    daemon.stop(check=False)
    assert daemon.start(LOG, workspace=None), "daemon didn't start"
    mark = len(log())
    t0 = time.time(); changed = None
    while time.time() - t0 < HOLD:
        time.sleep(1)
        if changed is None and saved(rest) != state0: changed = time.time() - t0
    check(f"{HOLD} s on the fullscreen Space: the desktop's saved places are as they were", changed is None, f"changed after {changed:.0f} s: {saved(rest)}" if changed else "")
    check("...and nothing was dropped from the layout", "dropped" not in log()[mark:], "\n".join(l for l in log()[mark:].splitlines() if "dropped" in l)[:300])

    # Back to the desktop.
    daemon.wmtool("greenbutton", hpid); full = False
    wait(lambda: space()[0] == desk[0], 6)
    same = wait(lambda: tiles(set(ids)) == orig, 8); time.sleep(1.5)
    now = tiles(set(ids))
    check("back on the desktop: all three tiles are as they were before the fullscreen (uneven splits and all)", same and now == orig,
          f"\n    before {orig}\n    after  {now}")

    # Miter knows which Space is the desktop: fullscreen once more drops nothing there.
    mark = len(log())
    daemon.ctl("focus", c); time.sleep(0.5)
    if frontmost() == hpid:
        daemon.wmtool("greenbutton", hpid, c); full = True
        wait(lambda: re.search(rf"- window {c}\b", log()[mark:]) is not None, 4); time.sleep(4.0)
        dropped = re.findall(rf"- window ({a}|{b})\b.*", log()[mark:])
        daemon.wmtool("greenbutton", hpid); full = False
        wait(lambda: space()[0] == desk[0], 6); time.sleep(2.0)
        check("fullscreen again: the desktop's tiles stay managed", not dropped and a in tiles(rest) and b in tiles(rest), f"{dropped} {tiles(rest)}")
    else:
        print("  SKIP  second fullscreen (the test app isn't frontmost)")
finally:
    if full: daemon.wmtool("greenbutton", hpid); time.sleep(2.0)
    for w in ids: daemon.ctl("close", w)
    time.sleep(0.8); open(cmd, "a").write("stop\n"); time.sleep(0.8)
    daemon.ctl("workspace", 1); daemon.ctl("ffm", "on")
    daemon.restore_user_daemon()

failed = [n for n, ok in results if not ok]
print(f"\n{len(results) - len(failed)}/{len(results)} passed" + (f"; FAILED: {failed}" if failed else ""))
print(f"daemon log: {LOG}")
