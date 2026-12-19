"""Starting at the lock screen: Miter restarted while the screen is locked (apps list no
windows over Accessibility then) keeps the saved layout, writes nothing over it, and has
every window where it was once the screen is unlocked: tiles and their sizes, a floating
window, a window on a hidden workspace. Also after a second restart during the same lock,
and when the WindowServer's on-screen list is empty too. The lock is simulated
(`--start-locked` / `--start-dark`, then `ctl simulate-wake` and `simulate-unlock`, the path
the real notifications take; the helpers' AX lists are emptied as at a real lock screen)
and lasts longer than every start-up grace period. Test windows only. Takes ~4 minutes.
Run under `caffeinate -di`.
"""
import json, os, re, signal, subprocess, sys, tempfile, time

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
import daemon

TMP = tempfile.mkdtemp(); LOG = f"{TMP}/daemon.log"
STATE = os.path.expanduser("~/Library/Application Support/miter/state.json")
# Past the 60 s of saved places and the 32 s of prune tries (both scaled by daemon.GRACE).
HOLD = int(os.environ.get("LOCK_SECONDS", str(int(100 * daemon.GRACE) + 5)))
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
def dump(): return subprocess.run([daemon.BIN, "ctl", "dump"], capture_output=True, text=True, timeout=6).stdout
def layout(mine):
    """What the test's windows look like to Miter: {wid: where}, the showing workspace, floating ones."""
    d, out, showing = dump(), {}, None
    for l in d.splitlines():
        m = re.match(r"display \d+ .*workspace (\d+)", l)
        if m: showing = int(m[1])
        m = re.match(r"\s+(\d+) \S.*?\((-?\d+),(-?\d+) (\d+)x(\d+)\)", l)
        if m and int(m[1]) in mine: out[int(m[1])] = ("showing", showing, tuple(map(int, m.groups()[1:])))
        m = re.match(r"\s+workspace (\d+) \(hidden\): (.*)", l)
        if m:
            for w in re.findall(r"(\d+) \S+", m[2]):
                if int(w) in mine: out[int(w)] = ("hidden", int(m[1]))
    fl = re.search(r"(?m)^floating: (.*)$", d)
    where = {int(l.split()[0]): tuple(int(x) for x in l.split()[3:7]) for l in daemon.wmtool("list").splitlines()}
    floating = sorted((int(w), where.get(int(w))) for w in re.findall(r"(\d+) \S+", fl[1]) if int(w) in mine) if fl else []
    return out, floating
def saved(mine):
    """The test windows' part of state.json, and the active workspaces."""
    s = json.load(open(STATE))
    return ({k: v for k, v in s.get("windows", {}).items() if int(k) in mine}, s.get("active"), s.get("layouts"))
def pid_of_daemon():
    return [int(p) for p in daemon.running().split()]

daemon.build()
daemon.stop(); assert daemon.start(LOG), "daemon didn't start"
cmds, ids = [], []
try:
    daemon.ctl("ffm", "off"); daemon.ctl("workspace", 7); time.sleep(0.5); daemon.ctl("layout", "dwindle")
    ca, (a, b, c) = helper(3, "a"); cmds.append(ca); ids += [a, b, c]
    cb, (d,) = helper(1, "b"); cmds.append(cb); ids.append(d)
    wait(lambda: all(re.search(rf"\+ window {w} ", log()) for w in ids), 5); time.sleep(0.6)
    daemon.ctl("focus", c); time.sleep(0.3); daemon.ctl("move", 9, "nofollow"); time.sleep(0.6)    # C on a hidden workspace
    daemon.ctl("focus", d); time.sleep(0.3); daemon.ctl("float"); time.sleep(0.6)                  # D floating
    daemon.ctl("focus", a); time.sleep(0.3); daemon.ctl("resize", 140, "height"); time.sleep(1.2)   # an uneven split
    mine = set(ids)
    before, floating = layout(mine)
    print("  before:", before, "floating", floating, flush=True)
    check("setup: two tiles showing (an uneven split), one window on a hidden workspace, one floating",
          before.get(c, ("",))[0] == "hidden" and [w for w, _ in floating] == [d] and before.get(a, ("",))[0] == "showing"
          and before[a][2][3] != before[b][2][3], f"{before} {floating}")

    def lock_and_restart(flag, kill=False):
        for cmd in cmds: open(cmd, "a").write("axhide\n")        # at the lock screen apps list no windows
        time.sleep(0.4)
        if kill:
            for p in pid_of_daemon(): os.kill(p, signal.SIGKILL)   # the test daemon, by pid
            wait(lambda: not daemon.running(), 5)
        else:
            daemon.stop(check=False)
        on_disk = open(STATE, "rb").read()             # what this start finds
        assert daemon.start(LOG, workspace=None, extra=[flag]), "daemon didn't start"
        return on_disk

    # 1. A restart at the lock screen, held past every grace period.
    on_disk = lock_and_restart("--start-locked")
    kept = saved(mine)
    check("the state saved at quit has the four windows", len(kept[0]) == 4, f"{kept[0]}")
    mark = len(log())
    t0 = time.time(); changed = None
    while time.time() - t0 < HOLD:
        time.sleep(1)
        if changed is None and open(STATE, "rb").read() != on_disk:
            now = saved(mine)
            changed = f"after {time.time() - t0:.0f} s: " + (", ".join(n for n, x, y in zip(("windows", "active", "layouts"), now, kept) if x != y) or "other keys")
    check(f"locked for {HOLD} s: the state file isn't written", changed is None, f"changed {changed}; windows now {saved(mine)[0]}" if changed else "")
    check("...and Miter says the screen is locked", "screen: locked since start" in dump(), "\n".join(l for l in dump().splitlines() if l.startswith(("screen", "focused"))))
    check("...and no window was dropped from the layout", "dropped" not in log()[mark:], "\n".join(l for l in log()[mark:].splitlines() if "dropped" in l or "screen" in l)[:300])

    # 2. Killed and started again during the same lock, this time with nothing on screen either.
    lock_and_restart("--start-dark", kill=True)
    time.sleep(45 * daemon.GRACE + 2)
    check("a second start during the lock (on-screen list empty too): still not written", open(STATE, "rb").read() == on_disk, f"{saved(mine)[0]}")

    # 3. Unlock: wake comes first, as on a real Mac.
    for cmd in cmds: open(cmd, "a").write("axshow\n")
    time.sleep(0.3)
    daemon.ctl("simulate-wake"); time.sleep(1.0); daemon.ctl("simulate-unlock")
    same = wait(lambda: layout(mine) == (before, floating), 10)
    after, floating2 = layout(mine)
    check("unlocked: every window is where it was (tiles and sizes, hidden workspace, floating)", same, f"\n    before {before} {floating}\n    after  {after} {floating2}")
    time.sleep(45 * daemon.GRACE + 2)                 # past the prune of restored tiles
    check("...and still is after the prune of restored tiles", layout(mine) == (before, floating), f"{layout(mine)}")
    check("...and the state saved now has the same places", saved(mine)[0] == kept[0], f"{saved(mine)[0]}")
finally:
    for cmd in cmds: open(cmd, "a").write("axshow\n")
    time.sleep(0.3)
    for w in ids: daemon.ctl("close", w)
    time.sleep(0.8)
    for cmd in cmds: open(cmd, "a").write("stop\n")
    time.sleep(0.6)
    daemon.ctl("workspace", 1); daemon.ctl("ffm", "on")
    daemon.restore_user_daemon()

failed = [n for n, ok in results if not ok]
print(f"\n{len(results) - len(failed)}/{len(results)} passed" + (f"; FAILED: {failed}" if failed else ""))
print(f"daemon log: {LOG}")
