"""Runs the end-to-end tests: one line per test, with its time.

    python3 probes/suite.py [quick|full|<test> ...] [--mode global|per_display]

quick: the everyday set (layout, borders, focus, closing, floating, sleep, settings; shared
workspaces too with two displays). full: every test (releases). Builds once; stops the user's
Miter once and puts it back once at the end (each test's own clean-up only stops its test copy);
keeps the display awake while it runs; stops at a locked or sleeping screen; checks at the end
that the user's windows are where they were. Tests that need two displays run only with two;
dropcheck (a person unplugs a display) only when named.
"""
import os, re, subprocess, sys, time

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
import daemon

QUICK = ["regress", "bordercheck", "compositorcheck", "closecheck", "floatcheck", "sleepcheck", "settingscheck", "globalcheck"]
TWO_DISPLAYS = {"globalcheck", "displaycheck"}
BY_HAND = {"dropcheck"}

def all_tests():
    names = sorted(f[:-3] for f in os.listdir(HERE) if f.endswith("check.py"))
    return ["regress"] + [n for n in names if n not in BY_HAND]

def windows():
    """The user's windows as the WindowServer has them: wid → (x, y, w, h)."""
    return {int(l.split()[0]): tuple(int(x) for x in l.split()[3:7]) for l in daemon.wmtool("list").splitlines()}

def hidden(r):
    disp = [tuple(int(x) for x in l.split()) for l in daemon.wmtool("displays").splitlines()]
    seen = sum(max(0, min(r[0] + r[2], d[0] + d[2]) - max(r[0], d[0])) * max(0, min(r[1] + r[3], d[1] + d[3]) - max(r[1], d[1])) for d in disp)
    return seen <= 34 * 2 + 1

def main():
    args = sys.argv[1:]
    mode = None
    if "--mode" in args:
        i = args.index("--mode"); mode = args[i + 1]; del args[i:i + 2]
    tests = QUICK if not args or args == ["quick"] else all_tests() if args == ["full"] else args
    two = len(daemon.wmtool("displays").splitlines()) == 2
    skipped = [t for t in tests if t in TWO_DISPLAYS and not two]
    tests = [t for t in tests if t not in skipped]

    daemon.require_session()
    keep_awake = subprocess.Popen(["caffeinate", "-dims", "-w", str(os.getpid())])
    before = windows()
    t0 = time.time()
    daemon.build()
    print(f"built in {time.time() - t0:.0f} s; {len(tests)} test(s)" + (f", skipped (one display): {', '.join(skipped)}" if skipped else ""), flush=True)
    env = dict(os.environ, MITER_PREBUILT="1", MITER_SUITE="1")
    if mode: env["MITER_TEST_MODE"] = mode
    failed, passed = [], 0
    try:
        for t in tests:
            why = daemon.session_problem()
            if why:
                print(f"stopped before {t}: {why}", flush=True); break
            s = time.time()
            r = subprocess.run([sys.executable, f"{HERE}/{t}.py"], env=env, capture_output=True, text=True)
            out = r.stdout + r.stderr
            m = re.findall(r"(\d+)/(\d+) passed", out)
            score = f"{m[-1][0]}/{m[-1][1]}" if m else "no result"
            ok = bool(m) and m[-1][0] == m[-1][1] and r.returncode == 0
            print(f"{'ok  ' if ok else 'FAIL'} {t:22s} {score:>7s}  {time.time() - s:5.0f} s", flush=True)
            if ok:
                passed += 1
            else:
                failed.append(t)
                for l in out.splitlines():
                    if "FAIL" in l or "Traceback" in l or "Error" in l:
                        print("       " + l.strip()[:300], flush=True)
    finally:
        daemon.restore_user_daemon()
        keep_awake.terminate()
    after = windows()
    moved = [w for w, r in before.items() if w in after and (after[w] != r if not hidden(r) else not hidden(after[w]))]
    print(f"\n{passed}/{passed + len(failed)} tests passed in {(time.time() - t0) / 60:.1f} min"
          + (f"; FAILED: {', '.join(failed)}" if failed else ""))
    print("the user's windows are where they were" if not moved else f"MOVED user windows: {moved}")
    sys.exit(1 if failed or moved else 0)

if __name__ == "__main__":
    main()
