#!/usr/bin/env python3
"""lagtest — does animation add lag? Measures, from when the daemon handles a
command: first visible change, 90% of the motion done, and final frame landed,
for every window that moves. Compares animation on vs off, rapid repeated
presses, and focusing a window of an app that is mid-animation.

Run from the repo root with the daemon built. Uses probes/slsprobe (independent
WindowServer watcher) and probes/helper --slow-resize (a Music-like slow app).
"""
import os, re, subprocess, sys, time, collections

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
S = os.environ.get("SCRATCH", "/tmp")
MACWM = f"{ROOT}/.build/debug/macwm"
LOG = f"{S}/lag-macwm.log"

def sh(cmd, **kw): return subprocess.run(cmd, shell=True, capture_output=True, text=True, **kw).stdout
def ctl(*a): subprocess.run([MACWM, "ctl", *map(str, a)])
def log_lines(): return open(LOG).read().splitlines()

def windows():
    out = {}
    for line in sh(f"{S}/listwins").splitlines():
        p = line.split(" | ")[0].split(" ", 1)
        out[int(p[0])] = p[1]
    return out

def watch(wids, ms):
    return subprocess.Popen([f"{ROOT}/probes/slsprobe", "watch", str(ms), *map(str, wids)],
                            stdout=subprocess.PIPE, text=True)

def parse_watch(out):
    ev = collections.defaultdict(list)
    for l in out.splitlines():
        if not l.startswith("CHG"): continue
        _, t, w, xy, wh = l.split()
        x, y = map(float, xy.split(",")); ww, hh = map(float, wh.split("x"))
        ev[int(w.split("=")[1])].append((int(t[2:]) / 1e6, (x, y, ww, hh)))
    return ev

def cmd_time(pattern, after_line):
    for l in log_lines()[after_line:]:
        m = re.match(r"\[([\d.]+)\] (.*)", l)
        if m and re.search(pattern, m[2]): return float(m[1])
    return None

def summarize(ev, t_cmd, names):
    rows = []
    for wid, frames in ev.items():
        if len(frames) < 2: continue
        f0 = frames[0][1]; ff = frames[-1][1]
        dist = max(abs(a - b) for a, b in zip(f0, ff))
        if dist < 1: continue
        first = frames[1][0] - t_cmd
        p90 = next(t for t, f in frames[1:] if max(abs(a - b) for a, b in zip(f, ff)) <= 0.1 * dist) - t_cmd
        landed = frames[-1][0] - t_cmd
        rows.append((names.get(wid, wid), first, p90, landed, len(frames) - 1))
    return rows

def run_case(label, wids, names, command, pattern, settle=1.2, ms=1100):
    n0 = len(log_lines())
    w = watch(wids, ms); time.sleep(0.15)
    command()
    out, _ = w.communicate()
    t = cmd_time(pattern, n0)
    rows = summarize(parse_watch(out), t, names)
    print(f"  {label}")
    for name, first, p90, landed, n in sorted(rows):
        print(f"    {name:14} motion starts {first:6.1f} ms | 90% there {p90:6.1f} ms | landed {landed:6.1f} ms | {n:2} frames")
    time.sleep(settle)
    return rows

def main():
    ctl("quit"); time.sleep(0.6)
    subprocess.Popen(f"nohup {MACWM} > {LOG} 2>&1 &", shell=True); time.sleep(1.8)
    ctl("ffm", "off"); time.sleep(0.2)
    cmdfile = f"{S}/lag-helper-cmd.txt"; open(cmdfile, "w").close()
    subprocess.Popen(f"nohup {ROOT}/probes/helper 2 {cmdfile} --slow-resize 90 > {S}/lag-helper.log 2>&1 &", shell=True)
    time.sleep(2.5)
    names = windows()
    helper = [w for w, n in names.items() if n.startswith("helper")]
    ghostty = next(w for w, n in names.items() if n.startswith("Ghostty"))
    for w in helper: names[w] = f"slow app {helper.index(w) + 1}"
    for w, n in list(names.items()):
        if not n.startswith("slow"): names[w] = n.split(" ")[0]
    wids = list(names)
    print("windows:", ", ".join(f"{n} ({w})" for w, n in names.items()))

    for anim in ("on", "off"):
        ctl("animate", anim); time.sleep(0.2)
        print(f"\n### animation {anim.upper()}")
        run_case("resize Ghostty +200 px wide", wids, names, lambda: ctl("resize", 200, "width", ghostty), r"^resize ")
        run_case("resize Ghostty back", wids, names, lambda: ctl("resize", -200, "width", ghostty), r"^resize ")
        run_case("resize slow app 1 +200 px tall", wids, names, lambda: ctl("resize", 200, "height", helper[0]), r"^resize ")
        run_case("resize slow app 1 back", wids, names, lambda: ctl("resize", -200, "height", helper[0]), r"^resize ")

    ctl("animate", "on"); time.sleep(0.2)
    print("\n### rapid presses (animation on): 8 × resize Ghostty +40 px, 40 ms apart")
    def burst():
        for _ in range(8): ctl("resize", 40, "width", ghostty); time.sleep(0.04)
    n0 = len(log_lines())
    w = watch(wids, 1600); time.sleep(0.15); burst(); out, _ = w.communicate()
    presses = [float(m[1]) for l in log_lines()[n0:] if (m := re.match(r"\[([\d.]+)\] resize ", l))]
    ev = parse_watch(out)
    for wid, frames in ev.items():
        if len(frames) > 1 and max(abs(a - b) for a, b in zip(frames[0][1], frames[-1][1])) >= 1:
            print(f"    {names.get(wid, wid):14} landed {frames[-1][0] - presses[-1]:6.1f} ms after the LAST press "
                  f"({frames[-1][0] - presses[0]:6.1f} ms after the first; {len(presses)} presses over {presses[-1] - presses[0]:.0f} ms)")
    time.sleep(1); ctl("resize", -320, "width", ghostty); time.sleep(1)

    print("\n### focus a window of an app that is mid-animation")
    for anim in ("on", "off"):
        ctl("animate", anim); time.sleep(0.2)
        n0 = len(log_lines())
        ctl("resize", 200, "height", helper[0]); time.sleep(0.03); ctl("focus", helper[1])
        time.sleep(1.2)
        got = [l for l in log_lines()[n0:] if "focus reached" in l]
        print(f"    animation {anim:3}: " + (re.sub(r"^\[[\d.]+\]\s+", "", got[-1]) if got else "no focus log"))
        ctl("resize", -200, "height", helper[0]); time.sleep(1)

    ctl("animate", "on"); ctl("ffm", "on")
    for w in helper: ctl("close", w)
    time.sleep(0.5); open(cmdfile, "a").write("stop\n"); time.sleep(1)

if __name__ == "__main__":
    main()
