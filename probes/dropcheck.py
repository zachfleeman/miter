"""Display drop-out and return, with a person unplugging: test windows open on
one display (the one you'll unplug); when it goes away they move to the
remaining display, and when it comes back they return to it, in their tiles.

Needs two displays connected. Run it, then follow the prompts it prints (and
writes to /tmp/miter-dropcheck.status): unplug the display, wait, plug it
back in. Run under `caffeinate -di`.

    python3 probes/dropcheck.py [--unplug left|right]   (default: right)
"""
import os, re, subprocess, sys, tempfile, time

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
import daemon

STATUS = "/tmp/miter-dropcheck.status"
TMP = tempfile.mkdtemp(); LOG = f"{TMP}/daemon.log"
results = []
def say(msg):
    print(msg, flush=True)
    open(STATUS, "w").write(msg + "\n")
def check(name, ok, detail=""):
    results.append((name, bool(ok))); print(f"  {'PASS' if ok else 'FAIL'}  {name}  {detail}", flush=True)
def displays(): return sorted(tuple(int(x) for x in l.split()) for l in daemon.wmtool("displays").splitlines())
def frames(): return {int(l.split()[0]): tuple(int(x) for x in l.split()[3:7]) for l in daemon.wmtool("list").splitlines()}
def inside(r, d): return r[0] >= d[0] - 2 and r[0] + r[2] <= d[0] + d[2] + 2 and r[1] >= d[1] - 2 and r[1] + r[3] <= d[1] + d[3] + 2
def wait(cond, secs):
    end = time.time() + secs
    while time.time() < end:
        if cond(): return True
        time.sleep(0.5)
    return bool(cond())

side = sys.argv[sys.argv.index("--unplug") + 1] if "--unplug" in sys.argv else "right"
ds = displays()
if len(ds) != 2: sys.exit(f"needs two displays connected, found {len(ds)}: {ds}")
target = ds[-1] if side == "right" else ds[0]
other = ds[0] if side == "right" else ds[-1]

daemon.build()
daemon.stop(); assert daemon.start(LOG), "daemon didn't start"
cmd = f"{TMP}/h.cmd"; open(cmd, "w").close()
subprocess.Popen([f"{HERE}/helper", "2", cmd, "--at", f"{target[0] + 100},{target[1] + 150}"],
                 stdout=open(f"{TMP}/h.log", "w"), stderr=subprocess.STDOUT)
wait(lambda: "READY" in open(f"{TMP}/h.log").read(), 5)
ids = [int(x) for x in re.findall(r"WIN idx=\d+ wid=(\d+)", open(f"{TMP}/h.log").read())]
wait(lambda: all(re.search(rf"\+ window {w} ", open(LOG).read()) for w in ids), 5)
time.sleep(1)
try:
    before = {w: frames()[w] for w in ids}
    check("test windows tiled on the display to unplug", all(inside(before[w], target) for w in ids), str(before))
    say(f"UNPLUG the {side} display now ({target[2]}x{target[3]}). Waiting up to 3 minutes…")
    gone = wait(lambda: len(displays()) == 1, 180)
    check("display went away", gone)
    if gone:
        time.sleep(3)
        rest = displays()[0]
        fr = frames()
        check("its windows moved to the remaining display", all(w in fr and inside(fr[w], rest) for w in ids), str({w: fr.get(w) for w in ids}))
        say(f"PLUG the {side} display back in. Waiting up to 3 minutes…")
        back = wait(lambda: len(displays()) == 2, 180)
        check("display came back", back)
        if back:
            time.sleep(4)
            now = displays(); t2 = now[-1] if side == "right" else now[0]
            fr = frames()
            check("its windows returned to it", all(w in fr and inside(fr[w], t2) for w in ids), str({w: fr.get(w) for w in ids}))
            check("...in the same tiles", all(fr.get(w) == before[w] for w in ids) or t2 != target,
                  str({w: (before[w], fr.get(w)) for w in ids}))
            log = open(LOG).read()
            check("logged as going away and coming back", "went away" in log and "came back" in log)
finally:
    say("Done.")
    for w in ids: daemon.ctl("close", w)
    time.sleep(0.8); open(cmd, "a").write("stop\n"); time.sleep(0.6)
    daemon.restore_user_daemon()

failed = [n for n, ok in results if not ok]
print(f"\n{len(results) - len(failed)}/{len(results)} passed" + (f"; FAILED: {failed}" if failed else ""))
print(f"daemon log: {LOG}")
