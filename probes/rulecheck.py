"""App and workspace rules: a new window of a ruled app opens
on its workspace (by index or by name), `focus = true` switches there, and
workspace_rules set a workspace's layout. Uses a copy of the user's config
with rules for the test windows. Test windows only. Run under `caffeinate -di`.
"""
import os, re, subprocess, sys, tempfile, time

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
import daemon

TMP = tempfile.mkdtemp(); LOG = f"{TMP}/daemon.log"; CONF = f"{TMP}/config.toml"
results = []
def check(name, ok, detail=""):
    results.append((name, bool(ok))); print(f"  {'PASS' if ok else 'FAIL'}  {name}  {detail}", flush=True)
def log(): return open(LOG).read()
def wait(cond, secs=3.0):
    end = time.time() + secs
    while time.time() < end:
        if cond(): return True
        time.sleep(0.1)
    return bool(cond())
def dump():
    daemon.ctl("dump"); time.sleep(0.3)
    return log().rsplit("focused:", 1)[-1]
def active(): return int(re.findall(r"workspace (\d+)\n", dump())[0])
def frames(): return {int(l.split()[0]): tuple(int(x) for x in l.split()[3:7]) for l in daemon.wmtool("list").splitlines()}

conf = open(os.path.expanduser("~/.config/miter/config.toml")).read()
assert "app_rules = [" in conf and "workspace_rules = []" in conf, "unexpected config layout"
conf = conf.replace("app_rules = [", '''app_rules = [
  { app_name = "helper", title_regex = "^probe-0$", workspace = 3 },
  { app_name = "helper", title_regex = "^probe-1$", workspace = "6", focus = true },''', 1)
conf = conf.replace("workspace_rules = []", '''workspace_rules = [
  { workspace = 7, layout = "master_stack" },
  { workspace = "9", layout = "scrolling" },
]''', 1)
conf = daemon.set_in_section(conf, "virtual_workspaces", "mode", '"per_display"')
open(CONF, "w").write(conf)

daemon.build()
daemon.stop(); assert daemon.start(LOG, extra=["--config", CONF]), "daemon didn't start"
time.sleep(1)
cmd = f"{TMP}/h.cmd"; open(cmd, "w").close()
ids = []
try:
    daemon.ctl("ffm", "off"); daemon.ctl("workspace", 1); time.sleep(0.4)
    check("unsupported rule parts are reported", 'workspace 9: layout "scrolling"' in log())
    subprocess.Popen([f"{HERE}/helper", "2", cmd], stdout=open(f"{TMP}/h.log", "w"), stderr=subprocess.STDOUT)
    wait(lambda: "READY" in open(f"{TMP}/h.log").read(), 5)
    p0, p1 = (int(x) for x in re.findall(r"WIN idx=\d+ wid=(\d+)", open(f"{TMP}/h.log").read())); ids = [p0, p1]
    check("probe-0 (workspace = 3, an index) opens on workspace 4",
          wait(lambda: re.search(rf"\+ window {p0} .*opened on workspace 4 \(rule\)", log()) is not None, 4))
    check("probe-1 (workspace = \"6\", a name, focus) opens on workspace 6 and we follow it",
          wait(lambda: re.search(rf"\+ window {p1} .*opened on workspace 6 \(rule\)", log()) is not None, 4)
          and wait(lambda: active() == 6, 2) and re.match(rf"\s*{p1}\b", dump()) is not None, f"active {active()}")
    # workspace 8 is master-stack: two windows there split ~55/45, not 50/50
    daemon.ctl("focus", p0); time.sleep(0.5)            # (shows workspace 4)
    daemon.ctl("move", 8); time.sleep(0.6)
    daemon.ctl("focus", p1); time.sleep(0.5)
    daemon.ctl("move", 8); time.sleep(0.9)
    fr = frames(); widths = sorted([fr[p0][2], fr[p1][2]], reverse=True)
    check("workspace_rules: workspace 8 uses master-stack", active() == 8 and widths[0] > widths[1] * 1.15, f"widths {widths}")
finally:
    for w in ids: daemon.ctl("close", w)
    time.sleep(0.8); open(cmd, "a").write("stop\n"); time.sleep(0.6)
    daemon.ctl("workspace", 1); time.sleep(0.3); daemon.ctl("ffm", "on")
    daemon.restore_user_daemon()

failed = [n for n, ok in results if not ok]
print(f"\n{len(results) - len(failed)}/{len(results)} passed" + (f"; FAILED: {failed}" if failed else ""))
print(f"daemon log: {LOG}")
