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
    rc, out, dt = miter("ctl", "quit")
    quit_reply = (rc, out.strip(), dt)
    daemon.stop()
check("ctl quit answers before Miter goes (exit 0)", quit_reply[0] == 0 and quit_reply[1].startswith("quit") and quit_reply[2] < 2, f"{quit_reply}")
rc, out, _ = miter("doctor", env=env)
check("doctor with Miter stopped: says so, and how to add the login item", rc == 1 and "isn't running" in out and "miter service install" in out, out.strip())
rc, out, _ = miter("ctl", "dump")
check("ctl with Miter stopped: 'isn't running', exit 1", rc == 1 and "isn't running" in out)

# A Miter that holds the socket but never answers (a stand-in, while Miter is stopped).
import socket, threading
SOCK = os.path.expanduser("~/Library/Application Support/miter/ctl.sock")
if os.path.exists(SOCK): os.unlink(SOCK)
srv = socket.socket(socket.AF_UNIX); srv.bind(SOCK); srv.listen(1)
held = []
threading.Thread(target=lambda: held.append(srv.accept()), daemon=True).start()
rc, out, dt = miter("doctor")
check("doctor, Miter not answering: says so after ~5 s, exit 1", rc == 1 and "not answering" in out and dt < 8, f"{dt:.1f} s: {out.strip()}")
srv.close(); os.unlink(SOCK)

# An exec host (manages nothing, as while waiting for permission) still answers doctor, and
# a program it starts gets SIGPIPE back (a pipeline like `yes | head` must finish).
script, done = f"{TMP}/pipe.sh", f"{TMP}/pipe.done"
open(script, "w").write(f"#!/bin/sh\nperl -e 'print $SIG{{PIPE}} // \"DEFAULT\"' > {done}\n"); os.chmod(script, 0o755)
hlog = f"{TMP}/host.log"
subprocess.run(["open", "-n", daemon.APP, "--args", "--exec-host", "--allow-exec", script, "--log", hlog], check=True)
end = time.time() + 5
while time.time() < end and not (os.path.exists(hlog) and "exec host" in open(hlog).read()): time.sleep(0.1)
rc, out, _ = miter("doctor")
check("doctor answers from a Miter that manages nothing", "ok  Miter" in out and "Accessibility" in out and "exec host" in out, out.strip())
miter("ctl", "exec", script)
end = time.time() + 8
while time.time() < end and not (os.path.exists(done) and os.path.getsize(done) > 0): time.sleep(0.05)
sig = open(done).read().strip() if os.path.exists(done) else "didn't run"
check("a program Miter starts doesn't inherit SIGPIPE ignored", sig == "DEFAULT", sig)
subprocess.run(["pkill", "-f", "--", "--exec-host --allow-exec " + script])
time.sleep(0.5)
daemon.restore_user_daemon()

failed = [n for n, ok in results if not ok]
print(f"\n{len(results) - len(failed)}/{len(results)} passed" + (f"; FAILED: {failed}" if failed else ""))
print(f"daemon log: {LOG}")
