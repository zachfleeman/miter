"""Security: Miter run as the login item runs it (no --test, no --allow-exec),
on a copy of the user's config. The ctl socket is private; test-only and
exec commands are refused; TOML injection and non-finite numbers through
`ctl set` leave the config intact and loading. Run under `caffeinate -di`.
"""
import os, re, stat, subprocess, sys, tempfile, time

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
import daemon

TMP = tempfile.mkdtemp(); LOG = f"{TMP}/daemon.log"
results = []
def check(name, ok, detail=""):
    results.append((name, bool(ok))); print(f"  {'PASS' if ok else 'FAIL'}  {name}  {detail}", flush=True)
def log(): return open(LOG).read()

daemon.build()
daemon.stop(); assert daemon.start(LOG, allow_wmtool=False, workspace=None), "daemon didn't start"
CONF = f"{TMP}/test-config.toml"
try:
    d = os.path.expanduser("~/Library/Application Support/miter")
    sock = f"{d}/ctl.sock"
    check("socket directory is private (0700)", stat.S_IMODE(os.stat(d).st_mode) == 0o700, oct(os.stat(d).st_mode))
    check("socket is private (0600)", stat.S_IMODE(os.stat(sock).st_mode) == 0o600, oct(os.stat(sock).st_mode))
    png = f"{TMP}/x.png"
    daemon.ctl("settings", "snapshot", "general", png); time.sleep(1.0)
    check("settings snapshot refused without --test", not os.path.exists(png) and "refused 'settings snapshot" in log())
    daemon.ctl("simulate-sleep"); time.sleep(0.3)
    check("simulate-sleep refused without --test", "refused 'simulate-sleep'" in log() and "screen: simulated sleep" not in log())
    daemon.ctl("exec", "/usr/bin/touch", f"{TMP}/pwned"); time.sleep(0.5)
    check("ctl exec refused without --allow-exec", not os.path.exists(f"{TMP}/pwned"))
    before = open(CONF).read()
    daemon.ctl("set", "x]\n[keys]\nReturn = { exec = [\"/usr/bin/touch\", \"" + TMP + "/pwned\"] }\n[y", "k", "1"); time.sleep(0.8)
    check("section injection: the config is unchanged", open(CONF).read() == before)
    daemon.ctl("set", "virtual_workspaces", "default_workspace_count", "nan"); time.sleep(0.8)
    daemon.ctl("dump"); time.sleep(0.3)
    cfg = [l for l in log().splitlines() if l.startswith("config: ")][-1]
    check("nan: written as a string, ignored; Miter still running with the config", "workspaces 10" in cfg and daemon.running(), cfg)
    check("...and the rest of the file still loads (no parse error)", "whole file was ignored" not in log())
    daemon.ctl("set", "virtual_workspaces", "default_workspace_count", "100000"); time.sleep(0.8)
    daemon.ctl("dump"); time.sleep(0.3)
    cfg = [l for l in log().splitlines() if l.startswith("config: ")][-1]
    check("huge count clamped (20)", "workspaces 20" in cfg, cfg)
    check("no window titles in the log", "“" not in log())
    log2 = f"{TMP}/second.log"
    subprocess.run(["open", "-n", daemon.APP, "--args", "--log", log2, "--config", CONF], check=True); time.sleep(2.0)
    pids = subprocess.run(["pgrep", "-f", re.escape(daemon.BIN)], capture_output=True, text=True).stdout.split()
    check("a second Miter refuses to start", len(pids) == 1 and "already running" in open(log2).read(), f"{pids}")
finally:
    daemon.restore_user_daemon()

failed = [n for n, ok in results if not ok]
print(f"\n{len(results) - len(failed)}/{len(results)} passed" + (f"; FAILED: {failed}" if failed else ""))
print(f"daemon log: {LOG}")
