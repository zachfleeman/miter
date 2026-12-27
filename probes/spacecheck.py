"""Hidden workspaces in a Space of Miter's own (`hide_in_space`, SpaceHider) instead of a display
corner: a switch takes windows off the screen and back at the same frames; a layout made while
hidden lands; a floating window keeps its place; quitting brings everything back; a Miter that
dies leaves nothing hidden, and the next one hides them again; one that hangs is ended by its
watchdog, and nothing stays hidden. Test windows only, workspaces 8-9.
Run under `caffeinate -di` (probes/suite.py does).
"""
import os, re, signal, subprocess, sys, tempfile, time

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
import daemon

TMP = tempfile.mkdtemp(); LOG = f"{TMP}/daemon.log"
SETTINGS = {"hide_in_space": "true", "hide_apps": "true"}
os.environ["WMTOOL_HIDDEN_FAR"] = "0"       # this test reads what's really on screen
results = []
def check(name, ok, detail=""):
    results.append((name, bool(ok))); print(f"  {'PASS' if ok else 'FAIL'}  {name}  {detail}", flush=True)
def log(): return open(LOG).read()
def wait(cond, secs=3.0):
    end = time.time() + secs
    while time.time() < end:
        v = cond()
        if v: return v
        time.sleep(0.05)
    return cond()
def onscreen():
    """On-screen windows (wmtool list is on-screen only): wid → frame."""
    return {int(l.split()[0]): tuple(int(x) for x in l.split()[3:7]) for l in daemon.wmtool("list").splitlines()}
def dump():
    return subprocess.run([daemon.BIN, "ctl", "dump"], capture_output=True, text=True).stdout

daemon.build()
daemon.stop(); assert daemon.start(LOG, settings=SETTINGS), "daemon didn't start"
cmd, hl = f"{TMP}/h.cmd", f"{TMP}/h.log"; open(cmd, "w").close()
cmd2, hl2 = f"{TMP}/h2.cmd", f"{TMP}/h2.log"; open(cmd2, "w").close()
cmd3, hl3 = f"{TMP}/h3.cmd", f"{TMP}/h3.log"; open(cmd3, "w").close()
ids = []
try:
    daemon.ctl("ffm", "off")
    d0 = dump()
    in_space = "hiding: in a Space of ours" in d0
    app_hide = "hiding: hiding off-workspace apps" in d0
    hiding_line = next((l for l in d0.splitlines() if l.startswith("hiding")), "no hiding line")
    check("dump: Space hiding or hybrid app hiding active", in_space or app_hide, hiding_line)
    subprocess.Popen([f"{HERE}/helper", "2", cmd], stdout=open(hl, "w"), stderr=subprocess.STDOUT)
    wait(lambda: "READY" in open(hl).read(), 5)
    a, b = (int(x) for x in re.findall(r"WIN idx=\d+ wid=(\d+)", open(hl).read())); ids = [a, b]
    wait(lambda: all(re.search(rf"\+ window {w} ", log()) for w in ids), 5)
    time.sleep(0.8)
    before = onscreen()
    check("setup: two tiles on workspace 9", a in before and b in before, f"{before.get(a)} {before.get(b)}")

    t0 = time.time(); daemon.ctl("workspace", 8)
    gone = wait(lambda: a not in onscreen() and b not in onscreen(), 2)
    check("switch away: both leave the screen", gone, f"after {time.time() - t0:.2f} s")
    d_hid = dump()
    check("...and no parking cover is needed",
          ("hiding: in a Space of ours (" in d_hid) if in_space else bool(re.search(r"hiding: hiding off-workspace apps \([1-9]\d* hidden\)", d_hid)),
          next((l for l in d_hid.splitlines() if l.startswith("hiding")), ""))
    t0 = time.time(); daemon.ctl("workspace", 9)
    back = wait(lambda: onscreen().get(a) == before[a] and onscreen().get(b) == before[b], 2)
    check("switch back: both back at the same frames", back, f"after {time.time() - t0:.2f} s: {onscreen().get(a)} {onscreen().get(b)}")

    if app_hide:
        # Split-workspace app: A on WS 8, B on WS 9 -> cannot app-hide, falls back to corner parking.
        daemon.ctl("focus", a); time.sleep(0.3)
        daemon.ctl("move", 8, "nofollow")
        split_ok = wait(lambda: b in onscreen() and a in onscreen() and onscreen()[a] != before[a], 2)
        check("split-workspace app: active window stays visible while sibling parks at corner",
              bool(split_ok), f"A={onscreen().get(a)} B={onscreen().get(b)}")
        # Switching to empty WS 7 keeps split-workspace apps corner-parked (AppKit's unhide() runs
        # constrainFrameRect: on overhanging corner-parked siblings, ripping them back onto screen).
        # Switching 7 -> 8 must NEVER flash hidden sibling B full-screen on screen!
        b_full = onscreen().get(b)
        daemon.ctl("workspace", 7)
        both_parked = wait(lambda: a in onscreen() and b in onscreen()
                           and onscreen()[a] != before[a] and onscreen()[b] != b_full, 2)
        check("split-workspace app stays corner-parked when all its workspaces hide (avoids AppKit unhide flash)",
              bool(both_parked), f"A={onscreen().get(a)} B={onscreen().get(b)}")
        # Return to WS 8 and sample rapidly to prove hidden sibling B NEVER flashes at its old full tile.
        daemon.ctl("workspace", 8)
        b_flashed = None
        end_sample = time.time() + 0.35
        while time.time() < end_sample:
            bf = onscreen().get(b)
            if bf is not None and b_full is not None and abs(bf[0] - b_full[0]) < 100 and abs(bf[1] - b_full[1]) < 100:
                b_flashed = bf
                break
            time.sleep(0.005)
        check("switch back to split app: hidden sibling stays parked (zero full-screen flash)",
              b_flashed is None and wait(lambda: a in onscreen() and onscreen()[a][0] < 100, 2),
              f"B_full={b_full} flashed={b_flashed} A={onscreen().get(a)} B={onscreen().get(b)}")
        # Consolidating A and B back onto WS 9 re-enables clean zero-sliver app hiding!
        daemon.ctl("focus", a); time.sleep(0.25); daemon.ctl("move", 9)
        wait(lambda: a in onscreen() and b in onscreen() and onscreen()[a][0] < 2000 and onscreen()[b][0] < 2000, 2)
        daemon.ctl("workspace", 7)
        all_off = wait(lambda: a not in onscreen() and b not in onscreen(), 2)
        check("consolidated back onto one workspace: app resumes zero-sliver app hiding",
              bool(all_off), f"onscreen: A={a in onscreen()} B={b in onscreen()}")
        daemon.ctl("workspace", 9)
        wait(lambda: a in onscreen() and b in onscreen(), 2)
        time.sleep(0.5)
        before = onscreen()

    # A layout made while hidden: B closes on the hidden workspace, A takes the whole tile.
    daemon.ctl("workspace", 8); wait(lambda: a not in onscreen(), 2)
    daemon.ctl("close", b); time.sleep(0.8)
    daemon.ctl("workspace", 9)
    full = wait(lambda: onscreen().get(a) and onscreen()[a][2] > before[a][2] + 100, 2)
    check("closed while hidden: its neighbour fills the workspace when it shows", full, f"A {onscreen().get(a)} (was {before[a]})")

    # Floating: keeps its place across a hide and show.
    daemon.ctl("focus", a); daemon.ctl("float"); time.sleep(0.8)
    fa = onscreen().get(a)
    daemon.ctl("workspace", 8); wait(lambda: a not in onscreen(), 2)
    daemon.ctl("workspace", 9)
    check("floating window: back where it was", wait(lambda: onscreen().get(a) == fa, 2), f"{fa} → {onscreen().get(a)}")
    daemon.ctl("float"); time.sleep(0.6)

    # Quit while A is hidden: it comes back.
    daemon.ctl("workspace", 8); wait(lambda: a not in onscreen(), 2)
    daemon.stop()
    check("quit with a workspace hidden: its window is back on screen", wait(lambda: a in onscreen(), 2), f"{onscreen().get(a)}")

    # A Miter that dies with A hidden: recovers cleanly on restart.
    assert daemon.start(LOG, workspace=None, settings=SETTINGS), "daemon didn't restart"
    daemon.ctl("workspace", 9); time.sleep(0.6); daemon.ctl("workspace", 8)
    wait(lambda: a not in onscreen(), 2)
    time.sleep(1.0)                                   # the state (workspace 8 showing) is saved 0.5 s after
    pid = int(subprocess.run(["pgrep", "-f", re.escape(daemon.BIN)], capture_output=True, text=True).stdout.split()[0])
    os.kill(pid, signal.SIGKILL)
    if in_space:
        check("Miter killed with A hidden: A comes back by itself", wait(lambda: a in onscreen(), 3), f"{onscreen().get(a)}")
    else:
        time.sleep(0.4)
    assert daemon.start(LOG, workspace=None, settings=SETTINGS), "daemon didn't restart"
    check("...and the next Miter keeps it hidden (its workspace isn't showing)", wait(lambda: a not in onscreen(), 5),
          f"{onscreen().get(a)}; dump: {next((l for l in dump().splitlines() if 'workspace 9' in l), '')}")

    # A Miter that hangs with A hidden: its watchdog (10 s, 2.5 in tests) ends it and restores A.
    hang = subprocess.Popen([daemon.BIN, "ctl", "simulate-hang", "30"], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    t0 = time.time()
    exited = wait(lambda: not daemon.running(), 10 * daemon.GRACE + 5)
    check("Miter hung with A hidden: the watchdog ends it", exited, f"after {time.time() - t0:.1f} s; " + (log().strip().splitlines()[-1][:120] if exited else "still running"))
    check("...and A comes back", wait(lambda: a in onscreen(), 3), f"{onscreen().get(a)}")
    hang.kill()
    assert daemon.start(LOG, workspace=None, settings=SETTINGS), "daemon didn't restart"

    # The batched AX read refused (an app that won't take it): windows are read one attribute at a time.
    daemon.ctl("workspace", 9); time.sleep(0.5)
    daemon.ctl("simulate-fault", "ax-batch", "on")
    subprocess.Popen([f"{HERE}/helper", "2", cmd2], stdout=open(hl2, "w"), stderr=subprocess.STDOUT)
    wait(lambda: "READY" in open(hl2).read(), 5)
    c, d = (int(x) for x in re.findall(r"WIN idx=\d+ wid=(\d+)", open(hl2).read())); ids += [c, d]
    tiled = wait(lambda: all(re.search(rf"\+ window {w} helper tiled", log()) for w in (c, d)), 5)
    check("batched AX read refused: new windows are still read and tiled", tiled,
          " | ".join(l.strip()[:100] for l in log().splitlines() if str(c) in l or str(d) in l)[:300])
    daemon.ctl("simulate-fault", "ax-batch", "off")
    time.sleep(1.0)
    tiles = onscreen()

    if in_space:
        # One more window, hidden on workspace 7 before hiding breaks.
        daemon.ctl("workspace", 7); time.sleep(0.5)
        subprocess.Popen([f"{HERE}/helper", "1", cmd3], stdout=open(hl3, "w"), stderr=subprocess.STDOUT)
        wait(lambda: "READY" in open(hl3).read(), 5)
        (e,) = (int(x) for x in re.findall(r"WIN idx=\d+ wid=(\d+)", open(hl3).read())); ids.append(e)
        wait(lambda: re.search(rf"\+ window {e} ", log()), 3); time.sleep(0.8)
        e_tile = onscreen().get(e)
        daemon.ctl("workspace", 9); time.sleep(0.8)

        # Hiding stops working (an update): nothing of the first batch goes, so Miter parks at corners
        # for the rest of the run, and windows hidden before come back at a corner, not in view.
        daemon.ctl("simulate-fault", "space-hide", "on")
        mark = len(log())
        daemon.ctl("workspace", 8)
        seen_e = []
        for _ in range(80):                       # 0.8 s: the hidden window comes out at a corner, never at its tile
            f = onscreen().get(e)
            if f is not None: seen_e.append(f)
            time.sleep(0.01)
        fell = wait(lambda: "parking at corners for the rest of this run" in log()[mark:], 2)
        check("hiding stops working: parking at corners for the rest of the run", fell and "hiding: parked at a display corner" in dump(),
              next((l for l in dump().splitlines() if l.startswith("hiding")), ""))
        parked = wait(lambda: all(w in onscreen() and onscreen()[w] != tiles.get(w) for w in (a, c, d)), 2)
        check("...the windows on screen are parked, not left there", parked, f"{[onscreen().get(w) for w in (a, c, d)]} (tiles {[tiles.get(w) for w in (a, c, d)]})")
        check("...a window hidden before comes out at a corner, never in view", e_tile is not None and e_tile not in seen_e
              and wait(lambda: e in onscreen() and onscreen()[e] != e_tile, 2), f"tile {e_tile}, seen {sorted(set(seen_e))[:3]}")
        daemon.ctl("workspace", 9)
        back = wait(lambda: all(onscreen().get(w) == tiles.get(w) for w in (a, c, d)), 3)
        check("...and come back to their tiles", back, f"{[onscreen().get(w) for w in (a, c, d)]} (tiles {[tiles.get(w) for w in (a, c, d)]})")
finally:
    for w in ids: daemon.ctl("close", w)
    time.sleep(0.6)
    for c_ in (cmd, cmd2, cmd3): open(c_, "a").write("stop\n")
    time.sleep(0.5)
    daemon.restore_user_daemon()

failed = [n for n, ok in results if not ok]
print(f"\n{len(results) - len(failed)}/{len(results)} passed" + (f"; FAILED: {failed}" if failed else ""))
print(f"daemon log: {LOG}")
sys.exit(1 if failed else 0)
