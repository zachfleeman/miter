"""Hop experiment (Fable's #2): after a click raised tile T over another app's
floating window F, how fast does each variant put F back in front, does F's
app become frontmost on the way, and does the keyboard end on T?

Runs Miter as an exec host (no window management), test windows only, with
a 2 ms sampler (path given as argv[1]). Run under `caffeinate -di`.
"""
import os, re, subprocess, sys, tempfile, time

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
import daemon

SAMPLER = sys.argv[1] if len(sys.argv) > 1 else f"{HERE}/hopsamp"
VARIANTS = os.environ.get("VARIANTS", "current,bare,bareWait").split(",")
REPEAT = int(os.environ.get("REPEAT", "4"))
TMP = tempfile.mkdtemp(); LOG = f"{TMP}/host.log"

def helper(n, tag):
    cmd, hl = f"{TMP}/{tag}.cmd", f"{TMP}/{tag}.log"; open(cmd, "w").close()
    subprocess.Popen([f"{HERE}/helper", str(n), cmd], stdout=open(hl, "w"), stderr=subprocess.STDOUT)
    end = time.time() + 5
    while time.time() < end and "READY" not in open(hl).read(): time.sleep(0.1)
    text = open(hl).read()
    return cmd, hl, int(re.search(r"READY pid=(\d+)", text)[1]), [int(w) for w in re.findall(r"WIN idx=\d+ wid=(\d+)", text)]
def keys(hl): return re.findall(r"KEY idx=(\d+)", open(hl).read())
def order(): return [int(l.split()[0]) for l in daemon.wmtool("list").splitlines()]

daemon.build()
daemon.stop()
subprocess.run(["open", "-n", daemon.APP, "--args", "--exec-host", "--allow-exec", daemon.WM, "--log", LOG], check=True)
end = time.time() + 5
while time.time() < end and not (os.path.exists(LOG) and "exec host" in open(LOG).read()): time.sleep(0.1)
H = int(daemon.wmtool("displays").split()[3])
cmds = []
try:
    acmd, alog, apid, (t,) = helper(1, "a"); cmds.append(acmd)
    bcmd, blog, bpid, (f,) = helper(1, "b"); cmds.append(bcmd)
    for c, ax, ay in [(acmd, 300, 300), (bcmd, 400, 380)]:
        open(c, "a").write(f"move 0 {ax} {H - ay - 352}\n")
    time.sleep(1.5)
    summary = {}
    for variant in VARIANTS:
        for rep in range(REPEAT):
            for attempt in range(6):
                daemon.wmtool("focusexp", bpid, f, f, "current", 0); time.sleep(0.25)   # F in front
                daemon.wmtool("focusexp", apid, t, t, "current", 0); time.sleep(0.35)   # "click": T raised over F
                o = order()
                if o.index(t) < o.index(f): break
            else:
                print(f"{variant:>9} #{rep+1}: couldn't get T over F; skipped", flush=True); continue
            samp = subprocess.Popen([SAMPLER, str(t), str(f), str(apid), str(bpid), "700"], stdout=subprocess.PIPE, text=True)
            time.sleep(0.03)
            daemon.wmtool("hopexp", apid, t, bpid, f, variant)
            out = samp.communicate()[0]
            k0 = len(keys(alog)); daemon.wmtool("press", 40, "none"); time.sleep(0.3)
            key_on_t = keys(alog)[k0:][-1:] == ["0"]
            m = re.search(r"TOTAL tile over float (\d+) ms, float app frontmost (\d+) ms", out)
            over, ffront = int(m[1]), int(m[2])
            end_front = out.strip().splitlines()[-2].split("front: ")[-1] if len(out.strip().splitlines()) > 1 else "?"
            summary.setdefault(variant, []).append((over, ffront, key_on_t, end_front))
            print(f"{variant:>9} #{rep+1}: tile over float {over:4d} ms, float app frontmost {ffront:4d} ms, "
                  f"key on tile {'Y' if key_on_t else 'n'}, ends with front: {end_front}", flush=True)
    print("\nvariant    tile-over-float (ms)   float-app-frontmost (ms)   keyboard ends on tile")
    for v, rows in summary.items():
        med = lambda xs: sorted(xs)[len(xs) // 2]
        print(f"{v:>9}   median {med([r[0] for r in rows]):4d} (max {max(r[0] for r in rows):4d})"
              f"      median {med([r[1] for r in rows]):4d} (max {max(r[1] for r in rows):4d})        {sum(r[2] for r in rows)}/{len(rows)}")
finally:
    for c in cmds: open(c, "a").write("stop\n")
    time.sleep(0.8)
    daemon.restore_user_daemon()
