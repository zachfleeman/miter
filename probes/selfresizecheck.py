"""A tiled window its app resizes by itself (Zoom widens its window as its chat opens and narrows it
as it closes): Miter puts it back in its tile within about half a second, not at the app's next
rescan, and the border ends around it. An app that keeps doing it is left where it puts the window
after 3 put-backs in 10 s (for 30 s), the border around it there. Test windows only, workspace 9.
Run under `caffeinate -di`."""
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
        v = cond()
        if v: return v
        time.sleep(0.01)
    return cond()
def frame(w):
    for l in daemon.wmtool("list").splitlines():
        if l.split()[0] == str(w): return tuple(int(x) for x in l.split()[3:7])
def ring_around(w):
    """The border is directly around the window's real frame (from the WindowServer)."""
    return daemon.border_of(w) is not None

daemon.build()
daemon.stop(); assert daemon.start(LOG), "daemon didn't start"
cmd, hl = f"{TMP}/h.cmd", f"{TMP}/h.log"; open(cmd, "w").close()
subprocess.Popen([f"{HERE}/helper", "2", cmd], stdout=open(hl, "w"), stderr=subprocess.STDOUT)
wait(lambda: "READY" in open(hl).read(), 5)
a, b = (int(x) for x in re.findall(r"WIN idx=\d+ wid=(\d+)", open(hl).read()))
try:
    wait(lambda: all(re.search(rf"\+ window {w} ", log()) for w in (a, b)), 5)
    daemon.ctl("ffm", "off"); daemon.ctl("focus", a); time.sleep(1.5)
    tile = frame(a)
    check("setup: A tiled and focused, its border around it", tile is not None and wait(lambda: ring_around(a), 2), f"{tile}")

    # The app widens A by itself, kept on screen: back in its tile within ~0.6 s.
    time.sleep(1.2)                                   # past the 1 s that guards Miter's own writes
    mark = len(log())
    t0 = time.time(); open(cmd, "a").write("grow 0 400\n")
    # A ~110 ms grow+put-back fits between wmtool polls: also trust Miter's own detector line (as below).
    grew = wait(lambda: frame(a) != tile or "left its tile by itself" in log()[mark:], 1)
    back = wait(lambda: frame(a) == tile, 2)
    took = time.time() - t0
    check("the app widens its tiled window: back in its tile, promptly", grew and back and took < 1.0, f"after {took:.2f} s; {frame(a)} (tile {tile})")
    check("...and the border is around it there", wait(lambda: ring_around(a), 1), f"{daemon.border_of(a)}")

    # Not focused: B is, and A's app widens A all the same (Miter hears of every tile's moves).
    daemon.ctl("focus", b); time.sleep(1.5)
    mark = len(log())
    t0 = time.time(); open(cmd, "a").write("grow 0 400\n")
    grew = wait(lambda: frame(a) != tile or "left its tile by itself" in log()[mark:], 1)
    back = wait(lambda: frame(a) == tile, 2)
    took = time.time() - t0
    check("...and when it isn't the focused window", grew and back and took < 1.0, f"after {took:.2f} s; {frame(a)} (tile {tile})")
    daemon.ctl("focus", a); time.sleep(1.2)

    # Narrowed by its app within a second of a write of ours (once ignored for good), then moved to
    # another workspace where its tile is the same size: in its tile there, not left narrow.
    time.sleep(1.2)
    open(cmd, "a").write("grow 0 400\n"); wait(lambda: frame(a) != tile, 1); wait(lambda: frame(a) == tile, 2)
    time.sleep(0.1); open(cmd, "a").write("grow 0 -300\n")              # right after the put-back
    t0 = time.time(); back = wait(lambda: frame(a) == tile, 2.5)
    check("narrowed by its app right after a put-back: back in its tile within 0.5 s", back and time.time() - t0 < 0.5, f"{time.time() - t0:.2f} s; {frame(a)} (tile {tile})")
    daemon.ctl("focus", a); time.sleep(0.3)

    # Rapid user-triggered toggles (Zoom clicking between 5 chats 0.6 s apart): every toggle is
    # put back promptly and MUST NOT trip the 30 s unprompted-fight pause.
    cx, cy = tile[0] + tile[2] // 2, tile[1] + tile[3] // 2
    mark = len(log())
    chat_ok = True
    for i, delta in enumerate((400, -300, 400, -300, 400)):
        time.sleep(0.45)
        iter_mark = len(log())
        daemon.wmtool("click", cx, cy)
        open(cmd, "a").write(f"grow 0 {delta}\n")
        grew = wait(lambda: frame(a) != tile or "left its tile by itself" in log()[iter_mark:], 0.8)
        back = wait(lambda: frame(a) == tile, 1.5)
        if not (grew and back):
            chat_ok = False; break
    check("5 rapid user-clicked chat toggles (< 1 s apart) all snap back without tripping 30 s pause",
          chat_ok and "keeps taking its window back" not in log()[mark:],
          f"final={frame(a)} tile={tile}")

    # App self-resizes while the user's left mouse button is still down in the window's interior:
    # must NOT be dropped and must NOT be misclassified as an edge-resize drag.
    import threading
    mark = len(log())
    t_hold = threading.Thread(target=lambda: daemon.wmtool("hold", cx, cy, 260))
    t_hold.start()
    time.sleep(0.14)                                   # button is down now (after 60 ms move)
    open(cmd, "a").write("grow 0 400\n")
    t_hold.join(timeout=3)
    back_after_hold = wait(lambda: frame(a) == tile, 1.5)
    new_hold = log()[mark:]
    check("self-resize during held interior click snaps back on release without starting a fake drag",
          bool(back_after_hold) and "drag started" not in new_hold and "split adjusted" not in new_hold,
          f"final={frame(a)} tile={tile}")

    # The app keeps doing it unprompted (no user clicks): after 3 put-backs within 1.2 s, it's left alone.
    time.sleep(1.3)                                    # fresh unprompted window
    mark = len(log())
    for _ in range(6):
        time.sleep(0.1)
        open(cmd, "a").write("grow 0 400\n")
        wait(lambda: frame(a) != tile, 0.3)
        wait(lambda: frame(a) == tile, 0.3)
    left = wait(lambda: "keeps taking its window back" in log()[mark:], 2)
    time.sleep(1.5)
    check("an app that takes its window back within 0.5 s of each put-back is left alone after 3", left and frame(a) != tile,
          f"{frame(a)}; " + " | ".join(l.strip()[:90] for l in log()[mark:].splitlines() if "tile" in l)[:300])
    check("...with the border around where the window is", wait(lambda: ring_around(a), 2), f"{frame(a)} {daemon.border_of(a)}")
finally:
    for w in (a, b): daemon.ctl("close", w)
    time.sleep(0.6)
    open(cmd, "a").write("stop\n"); time.sleep(0.5)
    daemon.restore_user_daemon()

failed = [n for n, ok in results if not ok]
print(f"\n{len(results) - len(failed)}/{len(results)} passed" + (f"; FAILED: {failed}" if failed else ""))
print(f"daemon log: {LOG}")
sys.exit(1 if failed else 0)
