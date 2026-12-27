"""Two-display check: test windows open on the second display;
checks tiling there, the border, focus between displays, independent workspaces
per display, swapping and dragging across displays, unplug/replug reconciliation,
and focus-follows-mouse across them.

The user's windows on the first display are only ever focused, or parked by
switching that display to an empty workspace (and shown again at the end);
never moved between displays, resized or closed. Run under `caffeinate -di`
with exactly two displays, the second to the right of the first.
"""
import os, re, subprocess, sys, tempfile, time

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(HERE)
sys.path.insert(0, HERE)
import daemon
BIN = daemon.BIN
WM, BT = f"{HERE}/wmtool", f"{HERE}/bordertool"
TMP = tempfile.mkdtemp()
LOG = f"{TMP}/daemon.log"
daemon.build()

def ctl(*a): subprocess.run([BIN, "ctl", *map(str, a)], capture_output=True, timeout=5)
def wm(*a): return daemon.wmtool(*a)
def frames(): return {int(l.split()[0]): tuple(int(x) for x in l.split()[3:7]) for l in wm("list").splitlines()}
def displays(): return [tuple(int(x) for x in l.split()) for l in wm("displays").splitlines()]
def dump():
    ctl("dump"); time.sleep(0.3)
    return open(LOG).read().rsplit("focused:", 1)[-1]
def focused():
    m = re.match(r"\s*(\S+)", dump()); return None if not m or m[1] == "none" else int(m[1])
def inside(r, d, slack=2):
    return r[0] >= d[0] - slack and r[1] >= d[1] - slack and r[0] + r[2] <= d[0] + d[2] + slack and r[1] + r[3] <= d[1] + d[3] + slack
def on_screen_area(r):
    total = 0
    for d in displays():
        w = min(r[0] + r[2], d[0] + d[2]) - max(r[0], d[0]); h = min(r[1] + r[3], d[1] + d[3]) - max(r[1], d[1])
        total += max(0, w) * max(0, h)
    return total
def border():
    b = subprocess.run([BT, "snap"], capture_output=True, text=True).stdout.split(" | ")[0].split()
    return None if b[0] == "none" or float(b[4]) < 0.5 else tuple(float(x) for x in b[:4])
def hugs(b, r): return b is not None and max(abs(b[0] + 2 - r[0]), abs(b[1] + 2 - r[1]), abs(b[2] - 4 - r[2]), abs(b[3] - 4 - r[3])) <= 2
def wait(cond, secs=2.0):
    end = time.time() + secs
    while time.time() < end:
        v = cond()
        if v: return v
        time.sleep(0.1)
    return cond()

results = []
def check(name, ok, detail=""):
    results.append((name, bool(ok)))
    print(f"  {'PASS' if ok else 'FAIL'}  {name}  {detail}", flush=True)
class Abort(Exception): pass
def expect_focus(allowed, step):
    f = focused()
    if f not in allowed:
        print(f"  ABORT  {step}: focus on {f}, expected one of {allowed}"); raise Abort
    return f

ds = displays()
if len(ds) != 2: sys.exit(f"needs exactly two displays, found {ds}")
d1, d2 = sorted(ds)
d1_idx = 0 if d1 == ds[0] else 1
d2_idx = 1 - d1_idx
user_before = frames()

daemon.stop()
assert daemon.start(LOG, workspace=None), "daemon didn't start"
helpers = []
def helper(n, at, tag):
    cmd, log = f"{TMP}/{tag}.cmd", f"{TMP}/{tag}.log"
    open(cmd, "w").close()
    subprocess.Popen([f"{HERE}/helper", str(n), cmd, "--at", f"{at[0]},{at[1]}"], stdout=open(log, "w"), stderr=subprocess.STDOUT)
    helpers.append(cmd)
    wait(lambda: "READY" in open(log).read(), 5)
    ids = [int(x) for x in re.findall(r"WIN idx=\d+ wid=(\d+)", open(log).read())]
    wait(lambda: all(re.search(rf"\+ window {w} ", open(LOG).read()) for w in ids), 5)
    return ids

def display2_to_test_ws():
    ctl("display", d2_idx); time.sleep(0.3); ctl("workspace", 8); time.sleep(0.4)

ids = []
try:
    ctl("ffm", "off")
    # Remember both displays' starting workspaces and which user windows are actually showing on
    # display 1 (hidden-workspace apps briefly unhide between suite tests when the prior test stops).
    init_dump = dump()
    found = re.findall(r"(?m)^display \d+ \((-?\d+),.*?\)\s+workspace (\d+)", init_dump)
    start1 = min(found, key=lambda t: int(t[0]))[1] if found else "1"
    start2 = max(found, key=lambda t: int(t[0]))[1] if len(found) > 1 else "1"
    d1_sec = re.search(rf"(?m)^display \d+ \({d1[0]},.*?\)\s+workspace {start1}\n((?:  \d+ .*\n)*)", init_dump)
    d1_showing = {int(m[1]) for m in re.finditer(r"(?m)^  (\d+) ", d1_sec[1])} if d1_sec else set()
    user_d1_before = frames()
    display2_to_test_ws()               # empty test workspace 8 so display 2's user windows stay untouched
    a, b, c = helper(3, (d2[0] + 100, d2[1] + 150), "h2"); ids += [a, b, c]
    time.sleep(1)
    fr = frames()
    check("windows opened on display 2 tile inside it", all(inside(fr[w], d2) for w in (a, b, c)), str({w: fr[w] for w in (a, b, c)}))
    users = [w for w in d1_showing if w in fr and w in user_d1_before]
    check("user's windows on display 1 untouched", all(fr.get(w) == user_d1_before[w] for w in users))

    ctl("focus", a); expect_focus({a}, "focus A")
    check("border on display 2 around A", wait(lambda: hugs(border(), frames()[a])), f"{border()} {frames()[a]}")

    # Focus between displays (works whether display 1 has user windows or is empty)
    ctl("display", "left"); time.sleep(0.5)
    f1 = focused()
    if users:
        check("focus display left lands on display 1", f1 is not None and inside(frames()[f1], d1), f"{f1}")
        check("border follows to display 1", wait(lambda: hugs(border(), frames()[f1])) if f1 else False)
    else:
        check("focus display left lands on empty display 1", f1 is None, f"{f1}")
        check("border hides on empty display 1", wait(lambda: border() is None), f"{border()}")
    ctl("display", "right"); time.sleep(0.5)
    check("focus display right returns to A", focused() == a, f"{focused()}")

    # Directional focus across the display edge
    left_most = min((a, b, c), key=lambda w: frames()[w][0])
    ctl("focus", left_most); expect_focus({left_most}, "focus leftmost")
    ctl("focus", "left"); time.sleep(0.4)
    f = focused()
    if users:
        check("focus left from display 2's left edge crosses to display 1", f is not None and inside(frames()[f], d1), f"{f}")
    else:
        check("focus left from display 2's left edge crosses to empty display 1", f is None, f"{f}")
    ctl("focus", a); expect_focus({a}, "back to A")

    # Per-display workspaces: display 2 switches, display 1 doesn't
    before1 = {w: frames()[w] for w in users}
    ctl("workspace", 7); time.sleep(0.6)
    fr = frames()
    check("display 2 → workspace 7 hides its windows", all(on_screen_area(fr[w]) <= 34 * 2 + 1 for w in (a, b, c)),
          str({w: fr[w] for w in (a, b, c)}))
    check("display 1 unaffected", all(fr.get(w) == before1[w] for w in users))
    ctl("workspace", 8); time.sleep(0.6)
    fr = frames()
    check("display 2 → workspace 8 shows them again", all(inside(fr[w], d2) for w in (a, b, c)))
    print("  dump:", " | ".join(l.strip() for l in dump().splitlines() if l.strip().startswith(("display", "workspace"))))

    # Across displays with test windows only: display 1 switches to an empty
    # workspace (the user's windows are parked, not moved), then one test
    # window opens there.
    ctl("display", "left"); time.sleep(0.4)
    ctl("workspace", 9); time.sleep(0.6)
    (d,) = helper(1, (d1[0] + 100, d1[1] + 150), "h1"); ids.append(d)
    time.sleep(0.8)
    check("test window D tiles on display 1 (workspace 9)", inside(frames()[d], d1), f"{frames()[d]}")

    ctl("focus", left_most); expect_focus({left_most}, "focus leftmost for cross-display focus")
    ctl("focus", "left"); time.sleep(0.4)
    check("focus left from display 2 crosses to populated display 1 (D) with border",
          focused() == d and wait(lambda: hugs(border(), frames()[d])), f"focused {focused()} border {border()} D {frames()[d]}")

    ctl("focus", left_most); expect_focus({left_most}, "focus leftmost for swap")
    ctl("swap", "left"); time.sleep(0.8)
    fr = frames()
    check("swap left across displays: leftmost ↔ D", inside(fr[left_most], d1) and inside(fr[d], d2),
          f"{left_most} {fr[left_most]}, D {fr[d]}")
    text = dump()
    ws_ok = re.search(rf"display \d+ \({d1[0]},.*?workspace 9.*?\n(?:  .*\n)*?  {left_most} ", text, re.S) is not None
    check("swapped window belongs to display 1's workspace 9", ws_ok, " | ".join(l.strip() for l in text.splitlines()[:12]))
    ctl("workspace", start1); time.sleep(0.6)
    fr = frames()
    check("display 1 back to starting workspace: swapped window hides with workspace 9",
          on_screen_area(fr[left_most]) <= 34 * 2 + 1 and all(fr.get(w) == user_d1_before[w] for w in users),
          f"{left_most} {fr[left_most]}")
    ctl("workspace", 9); time.sleep(0.6)

    # Drag across displays: D's display-2 tile onto the display-1 window
    src, dst = d, left_most
    s, t = frames()[src], frames()[dst]
    wm("drag", s[0] + s[2] // 2, s[1] + 12, t[0] + t[2] // 2, t[1] + t[3] // 2); time.sleep(1.0)
    fr = frames()
    check("drag D from display 2 onto display 1's window swaps them", inside(fr[d], d1) and inside(fr[left_most], d2),
          f"D {fr[d]}, {left_most} {fr[left_most]}")

    # Swap active workspaces between displays (per_display mode)
    ctl("focus", d); time.sleep(0.3)
    ctl("swapws", "right"); time.sleep(0.9)
    fr = frames()
    check("swapws right in per_display swaps D ↔ (A,B,C)", inside(fr[d], d2) and all(inside(fr[w], d1) for w in (a, b, c)),
          f"D {fr[d]} A {fr[a]}")
    ctl("swapws", "left"); time.sleep(0.9)
    fr = frames()
    check("swapws left swaps back", inside(fr[d], d1) and all(inside(fr[w], d2) for w in (a, b, c)),
          f"D {fr[d]} A {fr[a]}")

    # Per-display menu bar shows an independent bar on each display
    dump()
    mb = [l for l in open(LOG).read().splitlines() if l.startswith("menu bar:")][-1]
    check("per-display menu bar renders separate bars for both displays", "  |  " in mb, mb)

    # Move focused window directly to another display's workspace (`display = "next"`)
    ctl("focus", d); time.sleep(0.3)
    ctl("move", 7, "next"); time.sleep(0.8)
    check("move D to workspace 7 on other display: D on display 2, A hidden",
          inside(frames()[d], d2) and on_screen_area(frames()[a]) <= 34 * 2 + 1 and focused() == d,
          f"D {frames()[d]} A {frames()[a]} focused {focused()}")
    ctl("move", 9, "next"); time.sleep(0.8)
    ctl("display", "right"); time.sleep(0.3); ctl("workspace", 8); time.sleep(0.6)
    check("move D back to display 1 workspace 9, display 2 back to workspace 8",
          inside(frames()[d], d1) and all(inside(frames()[w], d2) for w in (a, b, c)),
          f"D {frames()[d]} A {frames()[a]}")

    # Unplugging display 2 while display 1's active workspace is empty brings display 2's active
    # windows into view on display 1; replugging returns them to display 2.
    two_id = int(max(re.findall(r"(?m)^display (\d+) \((-?\d+),", dump()), key=lambda t: int(t[1]))[0])
    ctl("display", "left"); time.sleep(0.3); ctl("workspace", 7); time.sleep(0.6)    # empty WS 7 on display 1
    ctl("focus", a); time.sleep(0.3)                                               # focused on display 2 WS 8
    ctl("simulate-display-off", two_id); time.sleep(3.5)
    fr = frames()
    check("per_display unplug: display 2's active windows show on display 1 (no empty screen)",
          all(inside(fr[w], d1) for w in (a, b, c)), f"A {fr.get(a)} B {fr.get(b)}")
    ctl("simulate-display-on", two_id); time.sleep(3.5)
    fr = frames()
    check("per_display replug: display 2's windows return to display 2",
          all(inside(fr[w], d2) for w in (a, b, c)), f"A {fr.get(a)} B {fr.get(b)}")
    # Floating an exiled window before replug keeps it floating without corrupting display 2's tile tree.
    ctl("simulate-display-off", two_id); time.sleep(3.5)
    ctl("focus", a); time.sleep(0.3); ctl("float"); time.sleep(0.5)
    ctl("simulate-display-on", two_id); time.sleep(3.5)
    d_replug = dump()
    a_floating_back = re.search(rf"floating:.*{a}\b.*on {two_id}", d_replug) is not None
    a_not_in_tiles = re.search(rf"(?m)^  {a} helper ", d_replug) is None
    check("exiled window floated before replug stays floating (not duplicated in tile tree)",
          a_floating_back and a_not_in_tiles and inside(frames()[a], d2),
          f"floating={a_floating_back} not_tiled={a_not_in_tiles} frame={frames().get(a)}")
    ctl("focus", a); time.sleep(0.3); ctl("float"); time.sleep(0.5)
    ctl("display", "left"); time.sleep(0.3); ctl("workspace", 9); time.sleep(0.6)

    # Focus follows mouse across displays
    ctl("ffm", "on"); time.sleep(0.3)
    for w in (d, a):
        r = frames()[w]; wm("move", r[0] + r[2] // 2, r[1] + r[3] // 2)
        ok = wait(lambda: focused() == w and hugs(border(), frames()[w]), 2)
        check(f"ffm onto {'D (display 1)' if w == d else 'A (display 2)'}", ok,
              f"wanted {w}, focused {focused()}, border {border()}, window {frames()[w]}")
    ctl("ffm", "off")
except Abort:
    pass
finally:
    if "two_id" in globals():
        ctl("simulate-display-on", two_id); time.sleep(0.5)
    for w in ids: ctl("close", w)
    time.sleep(0.8)
    for cmd in helpers: open(cmd, "a").write("stop\n")
    time.sleep(0.8)
    ctl("display", d1_idx); time.sleep(0.3)
    ctl("workspace", globals().get("start1", "1")); time.sleep(0.5)
    ctl("display", d2_idx); time.sleep(0.3)
    ctl("workspace", globals().get("start2", "1")); time.sleep(0.5)
    ctl("display", "main"); time.sleep(0.3)
    ctl("ffm", "on")
    daemon.restore_user_daemon()
    def is_hidden(r): return on_screen_area(r) <= 34 * 2 + 1
    def diffs():
        cur = frames()
        return {w: (user_before[w], cur[w]) for w in user_before if w in cur and not (
            cur[w] == user_before[w] if not is_hidden(user_before[w]) else (daemon.SUITE or is_hidden(cur[w])))}
    check("user's windows back where they were", wait(lambda: not diffs(), 4), str(diffs()))

failed = [n for n, ok in results if not ok]
print(f"\n{len(results) - len(failed)}/{len(results)} passed" + (f"; FAILED: {failed}" if failed else ""))
print(f"daemon log: {LOG}")
