"""Slow launches: an app whose first window only becomes an ordinary window a
couple of seconds after launch (no AX event when it does, as with Bear) is
still tiled soon after, on the workspace the user is on. Test window only.
Run under `caffeinate -di`.
"""
import os, re, subprocess, sys, tempfile, time

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
import daemon

TMP = tempfile.mkdtemp(); LOG = f"{TMP}/daemon.log"
results = []
def check(name, ok, detail=""):
    results.append((name, bool(ok))); print(f"  {'PASS' if ok else 'FAIL'}  {name}  {detail}", flush=True)

daemon.build()
daemon.stop(); assert daemon.start(LOG), "daemon didn't start"
time.sleep(2.5)                                   # so the helper counts as launched while miter runs
cmd = f"{TMP}/h.cmd"; open(cmd, "w").close()
subprocess.Popen([f"{HERE}/helper", "1", cmd, "--plain-first", "2"], stdout=open(f"{TMP}/h.log", "w"), stderr=subprocess.STDOUT)
try:
    end = time.time() + 8
    wid = None
    while time.time() < end:
        found = re.findall(r"WIN idx=\d+ wid=(\d+)", open(f"{TMP}/h.log").read())
        if found and re.search(rf"\+ window {found[0]} ", open(LOG).read()):
            wid = found[0]; break
        time.sleep(0.1)
    hl = open(f"{TMP}/h.log").read()
    check("window skipped while it isn't an ordinary window yet", "not tiling window" in open(LOG).read())
    check("tiled within ~1 s of becoming ordinary (no AX event)", wid is not None and "NORMAL" in hl)
    # An app whose window is on screen before its AX list has it (VS Code, Electron).
    c3, l3 = f"{TMP}/axlate.cmd", f"{TMP}/axlate.log"; open(c3, "w").close()
    subprocess.Popen([f"{HERE}/helper", "1", c3, "--ax-late", "3"], stdout=open(l3, "w"), stderr=subprocess.STDOUT)
    t0 = time.time(); ok = False
    while time.time() - t0 < 8:
        found = re.findall(r"WIN idx=\d+ wid=(\d+)", open(l3).read())
        if found and re.search(rf"\+ window {found[0]} ", open(LOG).read()): ok = True; break
        time.sleep(0.1)
    check("window missing from the AX list for 3 s: tiled once it's listed", ok and time.time() - t0 < 5, f"after {time.time() - t0:.1f} s")
    for w in re.findall(r"WIN idx=\d+ wid=(\d+)", open(l3).read()): daemon.ctl("close", w)
    time.sleep(0.5); open(c3, "a").write("stop\n")

    # Apps that become regular apps only after launching (Shapr3D): adopted anyway.
    for late, how in [(1, "by the launch re-checks"), (6, "when it activates")]:
        c2, l2 = f"{TMP}/late{late}.cmd", f"{TMP}/late{late}.log"; open(c2, "w").close()
        subprocess.Popen([f"{HERE}/helper", "1", c2, "--late-regular", str(late)], stdout=open(l2, "w"), stderr=subprocess.STDOUT)
        t0 = time.time()
        ok = False
        while time.time() - t0 < late + 4:
            found = re.findall(r"WIN idx=\d+ wid=(\d+)", open(l2).read())
            if found and re.search(rf"\+ window {found[0]} ", open(LOG).read()):
                ok = True; break
            time.sleep(0.1)
        check(f"app that becomes regular {late} s after launch: its window is tiled ({how})", ok, f"after {time.time() - t0:.1f} s")
        for w in re.findall(r"WIN idx=\d+ wid=(\d+)", open(l2).read()): daemon.ctl("close", w)
        time.sleep(0.5); open(c2, "a").write("stop\n")
finally:
    for w in re.findall(r"WIN idx=\d+ wid=(\d+)", open(f"{TMP}/h.log").read()): daemon.ctl("close", w)
    time.sleep(0.6); open(cmd, "a").write("stop\n"); time.sleep(0.6)
    daemon.restore_user_daemon()

failed = [n for n, ok in results if not ok]
print(f"\n{len(results) - len(failed)}/{len(results)} passed" + (f"; FAILED: {failed}" if failed else ""))
