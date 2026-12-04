"""First run: with no config file, Miter writes the shipped default
(Resources/default-config.toml) and runs with all its shortcuts; a change
through `ctl set` (as Settings does) keeps them all. Uses a temp config path.
Run under `caffeinate -di`.
"""
import os, re, sys, tempfile, time

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
import daemon

TMP = tempfile.mkdtemp(); LOG = f"{TMP}/daemon.log"
CONF = f"{TMP}/new/config.toml"                    # doesn't exist yet
DEFAULT = os.path.join(os.path.dirname(HERE), "Resources", "default-config.toml")
results = []
def check(name, ok, detail=""):
    results.append((name, bool(ok))); print(f"  {'PASS' if ok else 'FAIL'}  {name}  {detail}", flush=True)
def log(): return open(LOG).read()

shipped_keys = len(re.findall(r'(?m)^"[^"]+" = ', open(DEFAULT).read()))
daemon.build()
daemon.stop(); assert daemon.start(LOG, extra=["--config", CONF], workspace=None), "daemon didn't start"
try:
    check("no config: the default is written", os.path.exists(CONF) and open(CONF).read() == open(DEFAULT).read())
    m = re.search(r"(\d+) key bindings", log())
    check(f"...and all its shortcuts are active ({shipped_keys})", m and int(m[1]) == shipped_keys, m[0] if m else log()[:300])
    check("...nothing in it is unsupported", "not yet supported" not in log(), log()[:600])
    daemon.ctl("set", "settings.border", "width", "3"); time.sleep(0.8)
    m = re.findall(r"reloaded config: (\d+) keys", log())
    check("a Settings change keeps every shortcut", m and int(m[-1]) == shipped_keys, f"{m[-1:] if m else None}")
finally:
    daemon.restore_user_daemon()

failed = [n for n, ok in results if not ok]
print(f"\n{len(results) - len(failed)}/{len(results)} passed" + (f"; FAILED: {failed}" if failed else ""))
print(f"daemon log: {LOG}")
