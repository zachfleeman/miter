"""Border check: runs the daemon with three test windows and, after every
action that can move focus or the focused window, checks the border sits
exactly around the focused window (or is hidden when nothing is focused).
Also reports how the border tracks during animations. Stops before acting if
focus lands on a window that isn't a test window. Run under `caffeinate -di`.
"""
import subprocess, time, os, re, sys, tempfile
ROOT = os.path.expanduser("~/workspace/macwm"); BIN = f"{ROOT}/.build/release/macwm"
BT = os.path.join(os.path.dirname(os.path.abspath(__file__)), "bordertool")
subprocess.run(["make", "-s", "-C", os.path.dirname(os.path.abspath(__file__)), "bordertool", "helper"], check=True)
TMP = tempfile.mkdtemp(); LOG = f"{TMP}/daemon.log"
def ctl(*a): subprocess.run([BIN, "ctl", *map(str, a)], capture_output=True, timeout=5)
def snap():
    out = subprocess.run([BT, "snap"], capture_output=True, text=True).stdout.strip()
    bpart, wpart = out.split(" | ")
    border = None if bpart == "none" else tuple(float(x) for x in bpart.split())
    wins = {}
    for t in wpart.split():
        wid, r = t.split(":"); wins[int(wid)] = tuple(int(x) for x in r.split(","))
    return border, wins
def focused():
    ctl("dump"); time.sleep(0.25)
    m = re.findall(r"focused: (\S+)", open(LOG).read())
    return None if not m or m[-1] == "none" else int(m[-1])
results = []
class Abort(Exception): pass
def check(name, expect="focused", settle=0.7, any_focus=False):
    time.sleep(settle)
    border, wins = snap(); f = focused()
    if expect != "hidden" and f not in ids and not any_focus:
        print(f"  ABORT  {name}: focus is on {f}, not a test window; stopping before touching it"); raise Abort
    visible = border is not None and border[4] > 0.5
    if expect == "hidden":
        ok = not visible; detail = f"border {border}"
    else:
        w = wins.get(f)
        if w is None or not visible:
            ok = False; detail = f"focused {f} frame {w} border {border}"
        else:
            bx, by, bw, bh = border[:4]
            off = max(abs(bx + 2 - w[0]), abs(by + 2 - w[1]), abs(bw - 4 - w[2]), abs(bh - 4 - w[3]))
            ok = off <= 2; detail = f"focused {f} {w}  border-inset off {off:.0f}px"
    results.append((name, ok)); print(f"  {'PASS' if ok else 'FAIL'}  {name:38} {detail}", flush=True)
def track(name, wid, action, secs=0.6):
    p = subprocess.Popen([BT, "track", str(wid), str(secs)], stdout=subprocess.PIPE, text=True)
    time.sleep(0.02); action(); out = p.communicate()[0].strip()
    print(f"        tracking {name}: {out}", flush=True)

ctl("quit"); time.sleep(1.2)
d = subprocess.Popen([BIN, "--verbose"], stdout=open(LOG, "w"), stderr=subprocess.STDOUT); time.sleep(2.5)
cmd = f"{TMP}/h.cmd"; open(cmd, "w").close()
subprocess.Popen([f"{ROOT}/probes/helper", "3", cmd], stdout=open(f"{TMP}/h.log", "w"), stderr=subprocess.STDOUT)
time.sleep(3)
ids = [int(x) for x in re.findall(r"WIN idx=\d+ wid=(\d+)", open(f"{TMP}/h.log").read())]
a, b, c = ids[:3]
try:
    ctl("ffm", "off")
    for name, w in (("A", a), ("B", b), ("C", c)):
        ctl("focus", w); check(f"focus {name}")
    track("swap left", c, lambda: ctl("swap", "left")); check("after swap left")
    track("swap right", c, lambda: ctl("swap", "right")); check("after swap right")
    track("resize +150", c, lambda: ctl("resize", 150, "width")); check("after resize +150 width")
    track("resize -150", c, lambda: ctl("resize", -150, "width")); check("after resize -150 width")
    track("togglesplit", c, lambda: ctl("togglesplit")); check("after togglesplit")
    ctl("togglesplit"); check("togglesplit back")
    ctl("float"); check("float on")
    ctl("float"); check("float off")
    ctl("zoom"); check("zoom on")
    ctl("zoom"); check("zoom off")
    ctl("join", "left"); check("join left (stack)")
    ctl("unjoin"); check("unjoin")
    ctl("workspace", 5); check("empty workspace 5", expect="hidden")
    ctl("workspace", 1); check("back to workspace 1")
    ctl("focus", b); ctl("move", 5); check("move B to ws 5 (focus follows)")
    ctl("workspace", 5); check("ws 5 shows B")
    ctl("move", 1); check("move B back to ws 1")
    ctl("workspace", 1); check("ws 1 again")
    ctl("focus", b); ctl("toscratch"); check("B to scratchpad: focus moves to a visible window", any_focus=True)
    ctl("scratchpad"); check("scratchpad shown (B)")
    ctl("scratchpad"); check("scratchpad hidden")
    ctl("focus", a); ctl("ffm", "on"); time.sleep(0.3)
    for target, label in ((c, "C"), (a, "A")):
        border, wins = snap(); x, y, w_, h_ = wins[target]
        subprocess.run([f"{ROOT}/probes/wmtool", "move", str(x + w_ // 2), str(y + h_ // 2)])
        check(f"ffm onto {label}")
        if focused() != target: print(f"        (expected {target})")
    ctl("ffm", "off")
    ctl("focus", a); ctl("close", c); check("close C (unfocused)")
    ctl("focus", b); check("focus B in hidden scratchpad shows it")
    ctl("close", a); check("close A (B focused)")
except Abort:
    pass
finally:
    for w in ids: ctl("close", w)
    time.sleep(0.8); open(cmd, "a").write("stop\n"); time.sleep(0.8); ctl("ffm", "on")
    ctl("quit"); d.wait(timeout=5)
    subprocess.Popen(f"nohup '{BIN}' >> ~/Library/Logs/macwm.log 2>&1 &", shell=True); time.sleep(2)
fails = [n for n, ok in results if not ok]
print(f"{len(results) - len(fails)}/{len(results)} passed" + (f"; FAILED: {fails}" if fails else ""))
