"""Run the miter app for tests.

miter runs as build/Miter.app (signed with the local identity), so it has its
own Accessibility grant; the test process doesn't. Anything that needs the
grant, like posting mouse and key events, runs through the daemon:
`miter ctl exec wmtool ...` starts wmtool as a child of Miter.app.
"""
import atexit, json, os, re, subprocess, time, uuid

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(HERE)
APP = os.environ.get("MITER_APP", f"{ROOT}/build/Miter.app")   # MITER_APP: test another build
BIN = f"{APP}/Contents/MacOS/miter"
WM = f"{HERE}/wmtool"
USER_LOG = os.path.expanduser("~/Library/Logs/miter.log")


# Test copies run Miter's start-up grace periods at this fraction (`--grace-scale`): the same
# logic, a quarter of the waiting. Tests that wait them out scale their waits by it.
GRACE = float(os.environ.get("MITER_GRACE_SCALE", "0.25"))
# Set by probes/suite.py: built once for the run, and the user's Miter put back once at its end.
SUITE = os.environ.get("MITER_SUITE") == "1"


def build():
    if os.environ.get("MITER_PREBUILT") == "1":
        return
    subprocess.run([f"{ROOT}/scripts/bundle.sh"], check=True, capture_output=True)
    subprocess.run(["make", "-s", "-C", HERE, "helper", "wmtool", "bordertool"], check=True)


def ctl(*a):
    subprocess.run([BIN, "ctl", *map(str, a)], capture_output=True, timeout=5)


def running():
    """Pids of any Miter daemon: this build's or another's (the user's login item runs from
    /Applications). `miter ctl …` and other one-shot commands don't count."""
    return subprocess.run(["pgrep", "-f", r"Miter\.app/Contents/MacOS/miter( -|$)"], capture_output=True, text=True).stdout.strip()


def session_problem():
    """Why the tests can't run now, or None. On a locked or sleeping screen every app's AX
    window list is empty: stopping the user's Miter then leaves its parked windows in the
    corner, and a Miter started there forgets the saved layout."""
    import ctypes
    if "CGSSessionScreenIsLocked" in subprocess.run(["ioreg", "-n", "Root", "-d1", "-a"], capture_output=True, text=True).stdout:
        return "the screen is locked"
    cg = ctypes.CDLL("/System/Library/Frameworks/CoreGraphics.framework/CoreGraphics")
    if cg.CGDisplayIsAsleep(cg.CGMainDisplayID()):
        return "the display is asleep"
    return None


def require_session():
    why = session_problem()
    if why:
        raise SystemExit(f"not touching the running Miter: {why} (unlock, and run under `caffeinate -di`)")


# Test daemons start on this workspace (empty by convention), so test windows
# never squeeze, swap or stack the user's windows on workspace 1.
TEST_WORKSPACE = 9


USER_CONFIG = os.path.expanduser("~/.config/miter/config.toml")
# Settings the tests rely on, whatever the user's config says.
TEST_SETTINGS = {"floating_on_top": "false"}
# How hidden workspaces hide: in a Space of Miter's (the default) or parked at a corner
# (MITER_TEST_HIDING=corner: macOS before 26, or hide_in_space = false). Set either way, so the
# user's config doesn't decide it.
HIDING = "corner" if os.environ.get("MITER_TEST_HIDING") == "corner" else "space"
TEST_SETTINGS["hide_in_space"] = "true" if HIDING == "space" else "false"
TEST_SETTINGS["hide_apps"] = "true" if HIDING == "space" else "false"
if HIDING == "space":
    os.environ["WMTOOL_HIDDEN_FAR"] = "1"           # wmtool list: such a window far off screen
# The same, in other sections: (section, key) -> value. The border checks need it on.
# Tests were written for workspaces per display; globalcheck.py covers shared ones.
TEST_SECTION_SETTINGS = {("settings.border", "enabled"): "true", ("virtual_workspaces", "mode"): '"per_display"'}
if os.environ.get("MITER_TEST_MODE") in ("global", "per_display"):     # run the suite in the other mode
    TEST_SECTION_SETTINGS[("virtual_workspaces", "mode")] = f'"{os.environ["MITER_TEST_MODE"]}"'


def set_in_section(text, section, key, value):
    """`text` with `key = value` in [section] (replaced, or added at the section's top)."""
    lines = text.split("\n")
    try:
        start = next(i for i, l in enumerate(lines) if l.strip() == f"[{section}]")
    except StopIteration:
        return text.rstrip("\n") + f"\n\n[{section}]\n{key} = {value}\n"
    end = next((i for i in range(start + 1, len(lines)) if lines[i].strip().startswith("[")), len(lines))
    for i in range(start + 1, end):
        if re.match(rf"\s*{re.escape(key)}\s*=", lines[i]):
            lines[i] = f"{key} = {value}"
            return "\n".join(lines)
    lines.insert(start + 1, f"{key} = {value}")
    return "\n".join(lines)


def test_config(log, settings, sections=None):
    """The user's config with [settings] entries (and `sections`' (section, key) entries)
    replaced; written next to the log."""
    text = open(USER_CONFIG).read() if os.path.exists(USER_CONFIG) else "[settings]\n"
    if "[settings]" not in text:
        text = "[settings]\n" + text
    for k, v in settings.items():
        line = f"{k} = {v}"
        text, n = re.subn(rf"(?m)^{re.escape(k)}\s*=.*$", line, text)
        if not n:
            text = text.replace("[settings]\n", f"[settings]\n{line}\n", 1)
    for (section, k), v in {**TEST_SECTION_SETTINGS, **(sections or {})}.items():
        text = set_in_section(text, section, k, v)
    path = os.path.join(os.path.dirname(os.path.abspath(log)), "test-config.toml")
    open(path, "w").write(text)
    return path


def start(log, verbose=True, timeout=6, extra=(), allow_wmtool=True, workspace=TEST_WORKSPACE, settings=None, sections=None):
    """Start the app logging to `log`; True once it's managing windows.
    Test daemons allow `ctl exec` of wmtool (posting input) and start on
    TEST_WORKSPACE (workspace=None to stay put); the user's daemon does neither.
    They use the user's config with TEST_SETTINGS (and `settings`) applied,
    unless `extra` names a --config."""
    require_session()
    start_at = os.path.getsize(log) if os.path.exists(log) else 0
    if "--config" not in extra:
        extra = list(extra) + ["--config", test_config(log, {**TEST_SETTINGS, **(settings or {})}, sections)]
    args = ["open", "-n", APP, "--args", "--log", log] + (["--verbose"] if verbose else []) + list(extra)
    if allow_wmtool:
        args += ["--allow-exec", WM, "--test", "--grace-scale", str(GRACE)]
    global _restored
    _restored = False
    atexit.register(_restore_on_exit)          # even if the script dies early
    subprocess.run(args, check=True)
    end = time.time() + timeout
    while time.time() < end:
        if os.path.exists(log):
            with open(log) as f:
                f.seek(start_at)
                if "Miter running" in f.read():
                    global _start_showing
                    if allow_wmtool and _start_showing is None:
                        _start_showing = showing_now()
                        park_other_displays()
                    if allow_wmtool and workspace:
                        # On the main display, wherever the pointer or focus was left.
                        ctl("display", "main"); time.sleep(0.2)
                        ctl("workspace", workspace); ctl("layout", "dwindle"); time.sleep(0.4)
                    return True
        time.sleep(0.1)
    return False


# What the user's own Miter showed when a run stopped it, put back once it runs again. A file:
# under probes/suite.py the test that stops it isn't the process that brings it back.
USER_SHOWING = f"/tmp/miter-test-user-showing-{os.getuid()}.json"


def stop(timeout=5, check=True):
    if check and _restored:
        require_session()          # about to stop the user's own Miter
    if users_own_running():
        try:
            focused = re.search(r"(?m)^focused: (\d+)", subprocess.run([BIN, "ctl", "dump"], capture_output=True, text=True, timeout=5).stdout)
            with open(USER_SHOWING, "w") as f:
                json.dump({"showing": showing_now(), "focused": int(focused[1]) if focused else None}, f)
        except Exception:
            pass
    ctl("quit")
    end = time.time() + timeout
    while time.time() < end and running():
        time.sleep(0.1)
    if running():
        # One that isn't on the socket (an older copy): SIGTERM still restores its windows.
        subprocess.run(["pkill", "-TERM", "-f", r"Miter\.app/Contents/MacOS/miter( -|$)"], capture_output=True)
        end = time.time() + timeout
        while time.time() < end and running():
            time.sleep(0.1)
    return not running()


AGENT = os.path.expanduser("~/Library/LaunchAgents/dev.miter.plist")


_restored = True


def _restore_on_exit():
    if not _restored:
        restore_user_daemon()


def users_own_running():
    """Is the Miter that's running the user's login item (and nothing else)? Restarting it
    for nothing loses its layout if the screen happens to be locked."""
    pids = running().split()
    if len(pids) != 1 or not os.path.exists(AGENT):
        return False
    import plistlib
    with open(AGENT, "rb") as f:
        program = plistlib.load(f).get("ProgramArguments", [None])[0]
    cmd = subprocess.run(["ps", "-o", "command=", "-p", pids[0]], capture_output=True, text=True).stdout.strip()
    return bool(program) and BIN != program and (cmd == program or cmd.startswith(program + " ")) and "--test" not in cmd


_start_showing = None   # each display's workspace when this run's first test daemon started


def showing_now():
    """[(index, workspace)] from the running daemon: index 0 is the main display, then the
    others left to right, as `ctl display N` counts them."""
    out = subprocess.run([BIN, "ctl", "dump"], capture_output=True, text=True, timeout=5).stdout
    found = re.findall(r"(?m)^display (\d+) \((-?\d+),(-?\d+) .*?\)\s+workspace (\d+)", out)
    if not found:
        return []
    ordered = found[:1] + sorted(found[1:], key=lambda t: (int(t[1]), int(t[2])))
    return [(i, int(t[3])) for i, t in enumerate(ordered)]


def park_other_displays():
    """Displays other than the main one onto an empty workspace below the tests' 6-10, so no
    window of the user's shows beside the test's (it would take focus, get inactive borders, and
    with shared workspaces its workspace number isn't free). Put back by restore_user_daemon."""
    out = subprocess.run([BIN, "ctl", "dump"], capture_output=True, text=True, timeout=5).stdout
    used = {int(n) for n in re.findall(r"(?m)^display \d+ \(.*?\)\s+workspace (\d+)", out)}
    used |= {int(n) for n in re.findall(r"(?m)^\s+workspace (\d+) \(hidden\)", out)}
    used |= {int(n) for n in re.findall(r"\(workspace (\d+) on \d+\)", out)}
    for i, _ in showing_now()[1:]:
        free = next((n for n in range(1, 6) if n not in used), None)
        if free is None:
            return
        used.add(free)
        ctl("display", i); time.sleep(0.2)
        ctl("workspace", free); time.sleep(0.4)
    ctl("display", "main"); time.sleep(0.2)        # commands go to the main display again


def restore_user_daemon():
    """Leave one quiet daemon running, as the user runs it: the login item
    (launchd) if it's installed, else the app started directly."""
    global _restored
    _restored = True
    if users_own_running():
        return          # nothing to put back (a test that stopped early): don't restart it
    if running():
        # Every display back on the workspace it showed when the test began (a plain
        # "workspace 1" acts on whichever display has focus, maybe the other one).
        for i, ws in (_start_showing or [(0, 1)]):
            ctl("display", i); time.sleep(0.2)
            ctl("workspace", ws); time.sleep(0.3)
        ctl("display", "main"); time.sleep(0.2)
    stop(check=False)
    if SUITE:
        return          # probes/suite.py puts the user's Miter back once, when the run ends
    if os.path.exists(AGENT):
        subprocess.run([BIN, "service", "start"], capture_output=True)
        end = time.time() + 6
        while time.time() < end and not running():
            time.sleep(0.1)
        time.sleep(1)
    else:
        start(USER_LOG, verbose=False, allow_wmtool=False)
    _put_back_user_showing()


def _put_back_user_showing():
    """The user's displays on the workspaces they showed, and their window focused, as before the run."""
    if session_problem() or not running():
        return          # not at a locked or sleeping screen: kept for the next run's hand-back
    try:
        with open(USER_SHOWING) as f:
            saved = json.load(f)
        os.remove(USER_SHOWING)
    except Exception:
        return
    for i, ws in saved.get("showing") or []:
        ctl("display", i); time.sleep(0.2)
        ctl("workspace", ws); time.sleep(0.3)
    if saved.get("focused"):
        ctl("focus", saved["focused"]); time.sleep(0.2)


def post(*args, timeout=5):
    """Run wmtool through the daemon (so its events come from Miter.app);
    waits for it to finish and returns what it printed."""
    out = f"/tmp/miter-wmtool-{uuid.uuid4().hex}.out"
    ctl("exec", WM, "--out", out, *map(str, args))
    end = time.time() + timeout
    while time.time() < end and not os.path.exists(out):
        time.sleep(0.02)
    text = open(out).read() if os.path.exists(out) else ""
    for p in (out, out + ".part"):
        if os.path.exists(p):
            os.remove(p)
    return text


# wmtool subcommands that need the Accessibility grant (AX reads or posted
# events) run through the daemon; the rest (window lists) run directly.
NEEDS_GRANT = {"hold", "axattrs", "axframe", "axeui", "axwrite", "presspair", "axwatch", "greenbutton", "rightclick", "releasemods", "click", "axlist", "raise", "press", "move", "drag", "focused", "pressfocus", "presswatch", "watchnew", "frontmost-to", "close"}


def wmtool(*args, timeout=15):
    if args and args[0] in NEEDS_GRANT:
        return post(*args, timeout=timeout)
    return subprocess.run([WM, *map(str, args)], capture_output=True, text=True).stdout


def stack():
    """Windows on layers 0-8, front to back, as this (another) process reads them:
    [(wid, owner, layer, (x, y, w, h))]."""
    out = []
    for l in wmtool("stack").splitlines():
        p = l.split()
        out.append((int(p[0]), p[2], int(p[3]), tuple(map(int, p[4:8]))))
    return out


def border_of(wid, st=None):
    """(Miter's border window around `wid`, how many windows lie between the two) or None.
    0 between: the border is directly above its window, so whatever is in front of the
    window is in front of the border."""
    st = st or stack()
    ids = [w for w, _, _, _ in st]
    if wid not in ids:
        return None
    x, y, w, h = next(f for i, _, _, f in st if i == wid)
    for i, owner, _, (bx, by, bw, bh) in st:
        m = x - bx
        if owner.lower() == "miter" and 0 < m <= 20 and by == y - m and bw == w + 2 * m and bh == h + 2 * m:
            return i, ids.index(wid) - ids.index(i) - 1
    return None


def border_check():
    """`ctl dump`'s self-check of the focused window's border, read from the WindowServer:
    {"off": px from the real frame, "over": ring samples over windows in front, "under":
    ring samples under windows behind, "samples": n, "place": where it is in the window order,
    "calls": how often Miter has ordered a border}."""
    out = subprocess.run([BIN, "ctl", "dump"], capture_output=True, text=True, timeout=5).stdout
    m = re.search(r"border check: (\d+) px off .*?: (\d+) of (\d+) samples; under windows behind: (\d+); in the window order: ([^(]*)\(order calls: (\d+|none)", out)
    return {"off": int(m[1]), "over": int(m[2]), "samples": int(m[3]), "under": int(m[4]), "place": m[5].strip(),
            "calls": 0 if m[6] == "none" else int(m[6])} if m else None   # "none": never had to order one


def border_right(wid):
    """Is the focused window `wid`'s border where it belongs: on its frame, directly above it
    in the window order (read here), none of the ring over or under another window?"""
    b, place = border_check(), border_of(wid)
    return bool(b and place and b["off"] <= 1 and b["over"] == 0 and b["under"] == 0 and b["samples"] > 0 and place[1] == 0)
