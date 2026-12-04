"""Focus experiment (Fable's #1): switching the keyboard between two windows of
one app, X → Y, while another app's window F sits over Y. For each method:
does F stay in front (no raise), is the app frontmost, does the app report Y
focused, and does a typed key land in Y?

Runs Miter as an exec host (no window management, so nothing reacts to the
focus changes), test windows only. Run under `caffeinate -di`.
"""
import os, re, subprocess, sys, tempfile, time

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
import daemon

TMP = tempfile.mkdtemp(); LOG = f"{TMP}/host.log"
TRIALS = [(m, int(g)) for m, g in (t.split(":") for t in os.environ.get(
    "TRIALS", "current:0,yabai:0,yabai:5,yabai:20,yabai:40,yabai400:0,yabai400:20,yabaiNoFront:0,yabaiNoFront:20").split(","))]
REPEAT = int(os.environ.get("REPEAT", "2"))

def helper(n, tag):
    cmd, log = f"{TMP}/{tag}.cmd", f"{TMP}/{tag}.log"; open(cmd, "w").close()
    subprocess.Popen([f"{HERE}/helper", str(n), cmd], stdout=open(log, "w"), stderr=subprocess.STDOUT)
    end = time.time() + 5
    while time.time() < end and "READY" not in open(log).read(): time.sleep(0.1)
    text = open(log).read()
    return cmd, log, int(re.search(r"READY pid=(\d+)", text)[1]), [int(w) for w in re.findall(r"WIN idx=\d+ wid=(\d+)", text)]

def order(): return [int(l.split()[0]) for l in daemon.wmtool("list").splitlines()]
def front(pid): return [int(x) for x in daemon.wmtool("focused", pid).split()[:2]]   # frontmost pid, app's focused wid
def keys(log): return re.findall(r"KEY idx=(\d+)", open(log).read())

daemon.build()
daemon.stop()
subprocess.run(["open", "-n", daemon.APP, "--args", "--exec-host", "--allow-exec", daemon.WM, "--log", LOG], check=True)
end = time.time() + 5
while time.time() < end and not (os.path.exists(LOG) and "exec host" in open(LOG).read()): time.sleep(0.1)
H = int(daemon.wmtool("displays").split()[3])
cmds = []
try:
    acmd, alog, apid, (x, y) = helper(2, "a"); cmds.append(acmd)
    bcmd, blog, bpid, (f,) = helper(1, "b"); cmds.append(bcmd)
    # X and Y side by side, F over Y (helper 'move' takes AppKit coordinates)
    for c, i, ax, ay in [(acmd, 0, 200, 300), (acmd, 1, 800, 300), (bcmd, 0, 900, 400)]:
        open(c, "a").write(f"move {i} {ax} {H - ay - 352}\n")
    time.sleep(1.5)                       # let the windows settle before the first reset
    results = {}
    for method, gap in TRIALS:
        for rep in range(REPEAT):
            # reset: F in front of Y, X has the keyboard
            daemon.wmtool("focusexp", bpid, f, f, "current", 0); time.sleep(0.25)
            daemon.wmtool("focusexp", apid, y, x, "current", 0); time.sleep(0.35)
            o = order(); pre = o.index(f) < o.index(y) and front(apid) == [apid, x]
            k0 = len(keys(alog))
            t0 = time.time()
            daemon.wmtool("focusexp", apid, x, y, method, gap); time.sleep(0.35)
            o = order(); fr = front(apid)
            daemon.wmtool("press", 40, "none"); time.sleep(0.3)
            ks = keys(alog)[k0:]
            row = dict(pre=pre, f_front=o.index(f) < o.index(y), app_front=fr[0] == apid,
                       ax_focus_y=fr[1] == y, key_in_y=ks[-1:] == ["1"])
            results.setdefault((method, gap), []).append(row)
            print(f"{method:>12} gap {gap:>2} ms  #{rep+1}: " + "  ".join(f"{k}={'Y' if v else 'n'}" for k, v in row.items()), flush=True)
    print("\nmethod         gap   F stays in front  app frontmost  app says Y  key lands in Y   (of runs with the precondition met)")
    for (method, gap), rows in results.items():
        ok = [r for r in rows if r["pre"]]
        n = len(ok)
        cnt = lambda k: sum(r[k] for r in ok)
        print(f"{method:>12}  {gap:>3}   {cnt('f_front')}/{n}               {cnt('app_front')}/{n}            {cnt('ax_focus_y')}/{n}         {cnt('key_in_y')}/{n}")
finally:
    for c in cmds: open(c, "a").write("stop\n")
    time.sleep(0.8)
    daemon.restore_user_daemon()
