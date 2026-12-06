"""ctl replies and `miter doctor`: ctl prints what the command did (dump's
state, a refusal with exit 1), doctor reports Accessibility, config, login
item, AX health, saved state; with Miter stopped, doctor says so. Uses a
throwaway login item (MITER_LAUNCHAGENT), never the user's. Run under
`caffeinate -di`.
"""
import os, subprocess, sys, tempfile, time

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
import daemon

TMP = tempfile.mkdtemp(); LOG = f"{TMP}/daemon.log"
results = []
def check(name, ok, detail=""):
    results.append((name, bool(ok))); print(f"  {'PASS' if ok else 'FAIL'}  {name}  {detail}", flush=True)
def miter(*a, env=None):
    t0 = time.time()
    r = subprocess.run([daemon.BIN, *a], capture_output=True, text=True, timeout=10, env=env)
    return r.returncode, r.stdout + r.stderr, time.time() - t0
env = dict(os.environ, MITER_LAUNCHAGENT=f"{TMP}/none.plist")   # no login item

daemon.build()
daemon.stop(); assert daemon.start(LOG, workspace=8), "daemon didn't start"
try:
    rc, out, dt = miter("ctl", "dump")
    check("ctl dump prints the state in the terminal", rc == 0 and "focused:" in out and "display " in out, f"{dt*1000:.0f} ms")
    rc, out, _ = miter("ctl", "workspace", "9")
    check("ctl workspace prints what it did", rc == 0 and "workspace 8 → 9" in out, out.strip())
    rc, out, _ = miter("ctl", "exec", "/bin/echo")
    check("a refused command says so and exits 1", rc == 1 and "refused" in out, out.strip())
    import socket
    for _ in range(3):                                   # send, then hang up before the reply
        c = socket.socket(socket.AF_UNIX); c.connect(os.path.expanduser("~/Library/Application Support/miter/ctl.sock"))
        c.sendall(b"dump"); c.close()
    time.sleep(1.0)
    check("a ctl client that hangs up early doesn't kill Miter", daemon.running() and miter("ctl", "dump")[0] == 0)
    rc, out, _ = miter("doctor")
    lines = out.strip().splitlines()
    check("doctor: every line is ok/!!", lines and all(l.startswith(("ok  ", "!!  ")) for l in lines), out)
    check("doctor: Accessibility allowed", any(l.startswith("ok  Accessibility") for l in lines))
    check("doctor: names the config", any("config " in l for l in lines))
finally:
    daemon.ctl("workspace", 1)
    daemon.stop()
rc, out, _ = miter("doctor", env=env)
check("doctor with Miter stopped: says so, and how to add the login item", rc == 1 and "isn't running" in out and "miter service install" in out, out.strip())
rc, out, _ = miter("ctl", "dump")
check("ctl with Miter stopped: 'isn't running', exit 1", rc == 1 and "isn't running" in out)
daemon.restore_user_daemon()

failed = [n for n, ok in results if not ok]
print(f"\n{len(results) - len(failed)}/{len(results)} passed" + (f"; FAILED: {failed}" if failed else ""))
print(f"daemon log: {LOG}")
