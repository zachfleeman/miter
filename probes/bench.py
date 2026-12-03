#!/usr/bin/env python3
"""Head-to-head: macwm vs rift vs AeroSpace, same machine, same test windows.

Each WM runs alone with its own config; keys come from each config. Timings
start right before the keypress, in the process that posts it (wmtool), and
end when an independent observer sees the result. Animation is off for macwm
(rift's config has animate = false; AeroSpace doesn't animate).

    python3 probes/bench.py [macwm rift aerospace]
"""
import os, re, statistics, subprocess, sys, tempfile, time

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
PROBES = f"{ROOT}/probes"
sys.path.insert(0, f"{ROOT}/probes")
import daemon
MACWM = daemon.BIN
TMP = tempfile.mkdtemp(prefix="macwm-bench-")

H, L, ONE, TWO, RET = 4, 37, 18, 19, 36
WMS = {
    # name: (focus right, focus left, ws1, ws2, move-to-2-and-follow, new terminal, label)
    "macwm":     dict(new=(RET, "cmd"), new_label="built-in new_window"),
    "rift":      dict(new=(RET, "cmd"), new_label="osascript launcher script"),
    "aerospace": dict(new=(RET, "cmd,shift"), new_label="osascript launcher script"),
}

def run(*a, **kw): return subprocess.run(list(map(str, a)), capture_output=True, text=True, **kw).stdout
def wm(*a): return daemon.wmtool(*a)   # key posts and AX reads go through macwm.app (see daemon.py)
def ps_comm(): return run("ps", "-axo", "pid=,comm=")

def pid_of(fragment):
    for line in ps_comm().splitlines():
        pid, comm = line.strip().split(" ", 1)
        if fragment in comm: return int(pid)

def stop_all():
    run(MACWM, "ctl", "quit")
    run(f"{ROOT}/.build/debug/macwm", "ctl", "quit")
    run("rift", "service", "stop")
    run("killall", "AeroSpace")
    time.sleep(2)

def start(name):
    if name == "macwm":
        daemon.start(f"{TMP}/macwm.log")
        time.sleep(2.5)
        run(MACWM, "ctl", "animate", "off")
        run(MACWM, "ctl", "ffm", "off")
        return pid_of("macwm.app/Contents/MacOS/macwm")
    if name == "rift":
        run("rift", "service", "start"); time.sleep(3)
        return pid_of("/rift")
    if name == "aerospace":
        run("open", "-a", "AeroSpace"); time.sleep(4)
        return pid_of("AeroSpace.app")

def helper(count, tag):
    cmd, log = f"{TMP}/{tag}.cmd", f"{TMP}/{tag}.log"
    open(cmd, "w").close()
    subprocess.Popen(f"nohup '{PROBES}/helper' {count} '{cmd}' > '{log}' 2>&1 &", shell=True)
    for _ in range(100):
        time.sleep(0.05)
        if os.path.exists(log) and "READY" in open(log).read(): break
    text = open(log).read()
    return int(re.search(r"READY pid=(\d+)", text)[1]), cmd

def settle_time(out, ignore=()):
    """Time (ms after the keypress) of the last change to any window."""
    times = [float(l.split()[0]) for l in out.splitlines()
             if l and not l.endswith("initial") and int(l.split()[1]) not in ignore]
    return max(times) if times else None

def bench(name):
    print(f"\n=== {name} ===", flush=True)
    stop_all()
    wm_pid = start(name)
    h1, c1 = helper(2, f"{name}-h1")
    h2, c2 = helper(1, f"{name}-h2")
    time.sleep(2.5)
    wm("frontmost-to", h1); time.sleep(0.5)
    r = {}

    # Focus: alternate right/left.
    focus = []
    for i in range(20):
        out = wm("pressfocus", L if i % 2 == 0 else H, "alt", 1500).split()
        if out and out[0] != "timeout": focus.append(float(out[0]))
        time.sleep(0.3)
    r["focus"] = focus

    # Workspaces: move the focused test window to 2 (following), then alternate.
    wm("frontmost-to", h2); time.sleep(0.4)
    wm("presswatch", TWO, "cmd,shift", 800); time.sleep(0.6)
    ws = []
    for i in range(10):
        out = wm("presswatch", ONE if i % 2 == 0 else TWO, "cmd", 700)
        t = settle_time(out)
        if t is not None: ws.append(t)
        time.sleep(0.4)
    wm("presswatch", ONE, "cmd", 400)
    r["workspace"] = ws

    # New terminal window: keypress → new window first visible / settled.
    key, mods = WMS[name]["new"]
    first, settled = [], []
    wm("frontmost-to", h1); time.sleep(0.4)
    for i in range(5):
        before = set(int(l.split()[0]) for l in wm("list").splitlines())
        out = wm("presswatch", key, mods, 1800)
        new = [l.split() for l in out.splitlines() if not l.endswith("initial") and l.split()[1].isdigit()
               and int(l.split()[1]) not in before and "gone" not in l]
        visible = [float(p[0]) for p in new if len(p) >= 7 and float(p[6]) > 0]
        if visible:
            first.append(min(visible)); settled.append(max(float(p[0]) for p in new))
            wid = int(new[0][1])
            gpid = pid_of("Ghostty.app/Contents/MacOS/ghostty")
            wm("close", gpid, wid)
        time.sleep(1.2)
        wm("frontmost-to", h1); time.sleep(0.3)
    r["new_visible"], r["new_settled"] = first, settled

    # Idle cost: 20 s with no input.
    time.sleep(2)
    top = run("top", "-l", "3", "-s", "10", "-pid", wm_pid, "-stats", "pid,cpu,idlew,mem")
    rows = [l.split() for l in top.splitlines() if l.strip().startswith(str(wm_pid))]
    r["idle"] = rows[-1] if rows else None

    for c in (c1, c2): open(c, "a").write("stop\n")
    time.sleep(1.2)
    return r

def fmt(v):
    if not v: return "—"
    return f"{statistics.median(v):6.1f} ms (p90 {sorted(v)[int(len(v) * 0.9) - 1 if len(v) > 1 else 0]:6.1f}, n={len(v)})"

def main():
    # Key presses are posted through macwm.app (see daemon.py), so only macwm
    # can be measured from here now; rift/AeroSpace runs need a key poster
    # with its own Accessibility grant.
    names = sys.argv[1:] or ["macwm"]
    if any(n != "macwm" for n in names):
        sys.exit("only macwm can be benchmarked from here (keys are posted through macwm.app)")
    results = {}
    try:
        for n in names: results[n] = bench(n)
    finally:
        stop_all()
        daemon.restore_user_daemon()
    print("\n" + "-" * 100)
    for label, key in [("focus change (Option+H/L)", "focus"), ("workspace switch, all windows settled", "workspace"),
                       ("new terminal window: first visible", "new_visible"), ("new terminal window: settled", "new_settled")]:
        print(label)
        for n in names: print(f"   {n:10} {fmt(results[n][key])}" + (f"   [{WMS[n]['new_label']}]" if key.startswith("new") else ""))
    print("idle, 20 s (pid cpu% idle-wakeups mem)")
    for n in names: print(f"   {n:10} {' '.join(results[n]['idle'] or ['—'])}")
    print(f"logs: {TMP}")

if __name__ == "__main__":
    main()
