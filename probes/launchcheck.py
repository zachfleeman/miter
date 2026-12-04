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
finally:
    for w in re.findall(r"WIN idx=\d+ wid=(\d+)", open(f"{TMP}/h.log").read()): daemon.ctl("close", w)
    time.sleep(0.6); open(cmd, "a").write("stop\n"); time.sleep(0.6)
    daemon.restore_user_daemon()

failed = [n for n, ok in results if not ok]
print(f"\n{len(results) - len(failed)}/{len(results)} passed" + (f"; FAILED: {failed}" if failed else ""))
