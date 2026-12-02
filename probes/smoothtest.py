#!/usr/bin/env python3
"""smoothtest — how smooth is a layout animation, as the WindowServer shows it?

Per moving window: frame-interval median / p90 / max, largest single jump, and
RMS distance between each displayed frame and where the 303 ms easeOutQuint
curve says the window should be at that instant. Repeats each case and pools.

  SCRATCH=<dir> python3 probes/smoothtest.py <label> <resize-wid> <swap-left-wid>
"""
import os, re, subprocess, sys, time, collections, statistics

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
S = os.environ.get("SCRATCH", "/tmp")
MACWM = f"{ROOT}/.build/debug/macwm"
LOG = f"{S}/smooth-macwm.log"
DUR = 303.0

def ease(x):
    if x <= 0: return 0.0
    if x >= 1: return 1.0
    x1, y1, x2, y2 = 0.23, 1.0, 0.32, 1.0
    c = lambda t, a, b: 3*(1-t)**2*t*a + 3*(1-t)*t*t*b + t**3
    lo, hi, t = 0.0, 1.0, x
    for _ in range(50):
        v = c(t, x1, x2)
        if abs(v - x) < 1e-7: break
        lo, hi = (t, hi) if v < x else (lo, t)
        t = (lo + hi) / 2
    return c(t, y1, y2)

def ctl(*a): subprocess.run([MACWM, "ctl", *map(str, a)])
def log_lines(): return open(LOG).read().splitlines()

def watch(wids, ms):
    return subprocess.Popen([f"{ROOT}/probes/slsprobe", "watch", str(ms), *map(str, wids)],
                            stdout=subprocess.PIPE, text=True)

def parse(out):
    ev = collections.defaultdict(list)
    for l in out.splitlines():
        if not l.startswith("CHG"): continue
        _, t, w, xy, wh = l.split()
        x, y = map(float, xy.split(",")); ww, hh = map(float, wh.split("x"))
        ev[int(w.split("=")[1])].append((int(t[2:]) / 1e6, (x, y, ww, hh)))
    return ev

def cmd_time(pattern, after):
    for l in log_lines()[after:]:
        m = re.match(r"\[([\d.]+)\] (.*)", l)
        if m and re.search(pattern, m[2]): return float(m[1])

def measure(wids, command, pattern, reps, stats, names):
    for _ in range(reps):
        for sign in (1, -1):
            n0 = len(log_lines())
            w = watch(wids, 700); time.sleep(0.12)
            command(sign)
            out, _ = w.communicate()
            t0 = cmd_time(pattern, n0)
            for wid, fr in parse(out).items():
                if len(fr) < 3: continue
                start, end = fr[0][1], fr[-1][1]
                if max(abs(a - b) for a, b in zip(start, end)) < 1: continue
                times = [t for t, _ in fr[1:]]
                iv = [b - a for a, b in zip(times, times[1:])]
                jumps = [max(abs(a - b) for a, b in zip(p[1], q[1])) for p, q in zip(fr, fr[1:])]
                errs = []
                for t, f in fr[1:]:
                    if t - t0 > DUR: break
                    e = ease((t - t0) / DUR)
                    ideal = [s + (d - s) * e for s, d in zip(start, end)]
                    errs.append(max(abs(a - b) for a, b in zip(f, ideal)))
                s = stats[names.get(wid, wid)]
                s["frames"].append(len(fr) - 1); s["iv"] += iv; s["jump"].append(max(jumps)); s["err"] += errs
            time.sleep(0.5)

def report(title, stats):
    print(f"  {title}")
    for name, s in stats.items():
        iv = sorted(s["iv"]) or [0]
        p90 = iv[int(len(iv) * 0.9)] if len(iv) > 1 else iv[0]
        rms = (sum(e * e for e in s["err"]) / len(s["err"])) ** 0.5 if s["err"] else 0
        print(f"    {name:8} {statistics.mean(s['frames']):4.1f} frames | gap median {statistics.median(iv):5.1f} ms, "
              f"p90 {p90:5.1f}, max {iv[-1]:5.1f} | biggest jump {max(s['jump']):4.0f} px | off-curve RMS {rms:4.1f} px")

def main():
    label, rwid, swid = sys.argv[1], int(sys.argv[2]), int(sys.argv[3])
    ctl("quit"); time.sleep(0.6)
    subprocess.Popen(f"nohup {MACWM} > {LOG} 2>&1 &", shell=True); time.sleep(1.8)
    ctl("ffm", "off"); time.sleep(0.2)
    names = {}
    for line in subprocess.run(f"{S}/listwins", shell=True, capture_output=True, text=True).stdout.splitlines():
        p = line.split(" | ")[0].split(" ", 1); names[int(p[0])] = p[1].split(" ")[0]
    wids = list(names)
    # Seed per-app resize/move costs with a resize that nets out to zero.
    ctl("resize", -100, "width", rwid); time.sleep(0.8)
    ctl("resize", 100, "width", rwid); time.sleep(0.8)
    print(f"### {label}")
    st = collections.defaultdict(lambda: collections.defaultdict(list))
    measure(wids, lambda sg: ctl("resize", 300 * sg, "width", rwid), r"^resize ", 4, st, names)
    report(f"resize {names[rwid]} ±300 px (8 runs)", st)
    st = collections.defaultdict(lambda: collections.defaultdict(list))
    ctl("focus", swid); time.sleep(0.3)
    measure(wids, lambda sg: ctl("swap", "right" if sg > 0 else "left"), r"^swap ", 4, st, names)
    report("swap (move only, 8 runs)", st)
    ctl("ffm", "on")

if __name__ == "__main__":
    main()
