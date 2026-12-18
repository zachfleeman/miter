"""Run the miter app for tests.

miter runs as build/Miter.app (signed with the local identity), so it has its
own Accessibility grant; the test process doesn't. Anything that needs the
grant, like posting mouse and key events, runs through the daemon:
`miter ctl exec wmtool ...` starts wmtool as a child of Miter.app.
"""
import atexit, os, re, subprocess, time, uuid

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(HERE)
APP = os.environ.get("MITER_APP", f"{ROOT}/build/Miter.app")   # MITER_APP: test another build
BIN = f"{APP}/Contents/MacOS/miter"
WM = f"{HERE}/wmtool"
USER_LOG = os.path.expanduser("~/Library/Logs/miter.log")


def build():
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
TEST_SETTINGS = {}
# The same, in other sections: (section, key) -> value. The border checks need it on.
TEST_SECTION_SETTINGS = {("settings.border", "enabled"): "true"}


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


def test_config(log, settings):
    """The user's config with [settings] entries replaced; written next to the log."""
    text = open(USER_CONFIG).read() if os.path.exists(USER_CONFIG) else "[settings]\n"
    if "[settings]" not in text:
        text = "[settings]\n" + text
    for k, v in settings.items():
        line = f"{k} = {v}"
        text, n = re.subn(rf"(?m)^{re.escape(k)}\s*=.*$", line, text)
        if not n:
            text = text.replace("[settings]\n", f"[settings]\n{line}\n", 1)
    for (section, k), v in TEST_SECTION_SETTINGS.items():
        text = set_in_section(text, section, k, v)
    path = os.path.join(os.path.dirname(os.path.abspath(log)), "test-config.toml")
    open(path, "w").write(text)
    return path


def start(log, verbose=True, timeout=6, extra=(), allow_wmtool=True, workspace=TEST_WORKSPACE, settings=None):
    """Start the app logging to `log`; True once it's managing windows.
    Test daemons allow `ctl exec` of wmtool (posting input) and start on
    TEST_WORKSPACE (workspace=None to stay put); the user's daemon does neither.
    They use the user's config with TEST_SETTINGS (and `settings`) applied,
    unless `extra` names a --config."""
    require_session()
    start_at = os.path.getsize(log) if os.path.exists(log) else 0
    if "--config" not in extra:
        extra = list(extra) + ["--config", test_config(log, {**TEST_SETTINGS, **(settings or {})})]
    args = ["open", "-n", APP, "--args", "--log", log] + (["--verbose"] if verbose else []) + list(extra)
    if allow_wmtool:
        args += ["--allow-exec", WM, "--test"]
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
                    if allow_wmtool and workspace:
                        ctl("workspace", workspace); ctl("layout", "dwindle"); time.sleep(0.4)
                    return True
        time.sleep(0.1)
    return False


def stop(timeout=5, check=True):
    if check and _restored:
        require_session()          # about to stop the user's own Miter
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


def restore_user_daemon():
    """Leave one quiet daemon running, as the user runs it: the login item
    (launchd) if it's installed, else the app started directly."""
    global _restored
    _restored = True
    if running():
        ctl("workspace", 1); time.sleep(0.3)        # back to the user's workspace
    stop(check=False)
    if os.path.exists(AGENT):
        subprocess.run([BIN, "service", "start"], capture_output=True)
        end = time.time() + 6
        while time.time() < end and not running():
            time.sleep(0.1)
        time.sleep(1)
    else:
        start(USER_LOG, verbose=False, allow_wmtool=False)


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
NEEDS_GRANT = {"presspair", "axwatch", "greenbutton", "rightclick", "releasemods", "click", "axlist", "raise", "press", "move", "drag", "focused", "pressfocus", "presswatch", "watchnew", "frontmost-to", "close"}


def wmtool(*args, timeout=15):
    if args and args[0] in NEEDS_GRANT:
        return post(*args, timeout=timeout)
    return subprocess.run([WM, *map(str, args)], capture_output=True, text=True).stdout
