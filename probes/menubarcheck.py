"""Menu bar: clicking a workspace number switches to it; a right-click opens
the menu instead. Clicks are real mouse events at the numbers' positions
(from dump). Only test workspaces (7, 9) are clicked. Run under `caffeinate -di`.
"""
import os, re, subprocess, sys, tempfile, time

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
import daemon

TMP = tempfile.mkdtemp(); LOG = f"{TMP}/daemon.log"
results = []
def check(name, ok, detail=""):
    results.append((name, bool(ok))); print(f"  {'PASS' if ok else 'FAIL'}  {name}  {detail}", flush=True)
def log(): return open(LOG).read()
def menubar():
    daemon.ctl("dump"); time.sleep(0.3)
    return [l for l in log().splitlines() if l.startswith("menu bar:")][-1]
def spot(ws):
    m = re.search(rf"\b{ws}@(\d+),(\d+)", menubar())
    return (int(m[1]), int(m[2])) if m else None
def miter_pid(): return int(subprocess.run(["pgrep", "-f", re.escape(daemon.BIN)], capture_output=True, text=True).stdout.split()[0])

def pointer():
    """Where the pointer is now."""
    import ctypes
    class P(ctypes.Structure): _fields_ = [("x", ctypes.c_double), ("y", ctypes.c_double)]
    cg = ctypes.CDLL("/System/Library/Frameworks/CoreGraphics.framework/CoreGraphics")
    cg.CGEventCreate.restype = ctypes.c_void_p
    cg.CGEventGetLocation.restype = P; cg.CGEventGetLocation.argtypes = [ctypes.c_void_p]
    p = cg.CGEventGetLocation(cg.CGEventCreate(None))
    return int(p.x), int(p.y)

daemon.build()
daemon.stop(); assert daemon.start(LOG, workspace=8), "daemon didn't start"
home = pointer()
try:
    daemon.ctl("set", "settings.ui.menu_bar", "persistent_workspaces", "10"); time.sleep(0.8)
    check("dump gives each number's position", spot(9) is not None and spot(7) is not None, menubar())
    for ws in (9, 7):
        mark = len(log())
        daemon.wmtool("click", *spot(ws)); time.sleep(0.6)
        check(f"click on {ws}: switches to workspace {ws}", re.search(rf"workspace \d+ → {ws} ", log()[mark:]) is not None, log()[mark:][-200:])
    x, y = spot(9)                                            # (dump writes "workspace" lines too)
    mark = len(log())
    daemon.wmtool("rightclick", x, y)
    time.sleep(0.8)
    menus = [l for l in daemon.wmtool("owned", miter_pid()).splitlines() if int(l.split()[1]) >= 101]
    check("right-click: the menu opens", bool(menus), f"{daemon.wmtool('owned', miter_pid())}")
    check("...and doesn't switch workspace", re.search(r"workspace \d+ → ", log()[mark:]) is None)
    daemon.wmtool("press", 53, "none"); time.sleep(0.4)      # Escape closes the menu
finally:
    daemon.wmtool("press", 53, "none")
    # Back where it was: left in the menu bar, the pointer ends up over whichever status item
    # slides under it when this Miter quits, and that item's tooltip can stay up for good.
    daemon.wmtool("move", *home)
    daemon.ctl("workspace", 1)
    daemon.restore_user_daemon()

failed = [n for n, ok in results if not ok]
print(f"\n{len(results) - len(failed)}/{len(results)} passed" + (f"; FAILED: {failed}" if failed else ""))
print(f"daemon log: {LOG}")
