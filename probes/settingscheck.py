"""Settings, through the window and through the file. On the harness's copy
of the config only (never the user's file):
- `ctl set` (the settings window's write path) rewrites just that line,
  keeping comments, and the change applies;
- an edit to the file by hand applies within a second (the watcher);
- border settings rebuild the border, leaving exactly one border window;
- the settings window opens unmanaged, the border steps aside while it's up
  and comes back when it closes.
Test windows only. Run under `caffeinate -di`.
"""
import os, re, subprocess, sys, tempfile, time

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
import daemon

TMP = tempfile.mkdtemp(); LOG = f"{TMP}/daemon.log"
CONF = f"{TMP}/test-config.toml"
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
    lines = log().splitlines()
    cfg = [l for l in lines if l.startswith("config: ")][-1]
    border = [l for l in lines if l.startswith("border:")][-1]
    return cfg, border
def miter_pid():
    return int(subprocess.run(["pgrep", "-f", re.escape(daemon.BIN)], capture_output=True, text=True).stdout.split()[0])
def owned():
    return [tuple(l.split()) for l in daemon.wmtool("owned", miter_pid()).splitlines()]
def border_windows(): return [w for w in owned() if w[1] == "0"]   # borders are on their windows' level (settings closed here)

daemon.build()
daemon.stop(); assert daemon.start(LOG), "daemon didn't start"
assert os.path.exists(CONF), "the harness didn't write its config copy"
cmd = f"{TMP}/a.cmd"; open(cmd, "w").close()
ids = []
try:
    daemon.ctl("ffm", "off"); daemon.ctl("workspace", 7); time.sleep(0.5)
    subprocess.Popen([f"{HERE}/helper", "1", cmd], stdout=open(f"{TMP}/a.log", "w"), stderr=subprocess.STDOUT)
    wait(lambda: "READY" in open(f"{TMP}/a.log").read(), 5)
    (t,) = [int(w) for w in re.findall(r"WIN idx=\d+ wid=(\d+)", open(f"{TMP}/a.log").read())]; ids.append(t)
    wait(lambda: re.search(rf"\+ window {t} ", log()) is not None, 5)
    daemon.ctl("focus", t); time.sleep(0.8)
    cfg, border = dump()
    check("dump reports the config in use (the harness copy)", CONF in cfg, cfg)

    before = open(CONF).read()
    daemon.ctl("set", "settings.border", "width", "5"); time.sleep(0.8)
    after = open(CONF).read()
    a, b = before.split("\n"), after.split("\n")
    changed = [(x, y) for x, y in zip(a, b) if x != y]
    check("ctl set: one line of the file changed, everything else (comments too) kept",
          len(a) == len(b) and len(changed) == 1 and re.match(r"width = 5\b", changed[0][1]), f"{changed}")
    cfg, border = dump()
    check("...and it applied (border 5 px)", "border 5.0/" in cfg, cfg)
    check("...with exactly one border window", len(border_windows()) == 1, f"{owned()}")

    daemon.ctl("set", "settings.layout.gaps.inner", "horizontal", "20"); time.sleep(0.8)
    cfg, _ = dump()
    check("ctl set gaps: applied", "gaps 20.0/" in cfg, cfg)

    mark = len(log())
    text = open(CONF).read()
    text = re.sub(r"(?m)^radius = .*$", "radius = 6", text, count=1)
    open(CONF, "w").write(text)                     # an edit made in an editor
    check("an edit to the file applies by itself (watcher)", wait(lambda: "config file changed: reloading" in log()[mark:], 2.5))
    time.sleep(0.3)
    cfg, _ = dump()
    check("...border radius 6", "border 5.0/6.0" in cfg, cfg)
    check("...still exactly one border window", len(border_windows()) == 1, f"{owned()}")
    mark = len(log())
    text = re.sub(r"(?m)^radius = .*$", "radius = 7", open(CONF).read(), count=1)
    open(CONF + ".tmp", "w").write(text); os.replace(CONF + ".tmp", CONF)   # how many editors save
    check("a save that replaces the file (rename) applies too", wait(lambda: "config file changed: reloading" in log()[mark:], 2.5))
    time.sleep(0.3)
    check("...radius 7", "border 5.0/7.0" in dump()[0], dump()[0])
    daemon.ctl("set", "settings.border", "radius", "auto"); time.sleep(0.8)
    cfg = dump()[0]
    blines = [l for l in log().splitlines() if l.startswith("border: around")]
    check("radius auto: border hugs the window's own corners (16 on macOS 27)",
          "border 5.0/auto" in cfg and blines and blines[-1].endswith("corner 16"), (blines or ["no border line"])[-1][-60:])
    daemon.ctl("set", "settings.border", "radius", "7"); time.sleep(0.6)

    daemon.ctl("set", "settings", "animation_curve", "ease_in_out"); time.sleep(0.6)
    daemon.ctl("set", "settings.layout", "master_ratio", "0.6"); time.sleep(0.6)
    daemon.ctl("set", "settings.border", "angle", "90"); time.sleep(0.6)
    text = open(CONF).read()
    text = re.sub(r"(?m)^active_colors\s*=.*\n", "", text)   # the user's own colours, if set
    text = text.replace("[settings.border]\n", '[settings.border]\nactive_colors = ["#ff0000", "#0000ff80"]\n', 1)
    open(CONF, "w").write(text); time.sleep(1.5)
    cfg, _ = dump()
    check("curve, master width, gradient angle and colors apply",
          "curve ease_in_out" in cfg and "master 0.6" in cfg and "at 90.0°" in cfg and "colors #ff0000,#0000ff80" in cfg, cfg)
    check("...still exactly one border window", len(border_windows()) == 1, f"{owned()}")
    daemon.ctl("set", "virtual_workspaces", "prevent_wrapping", "true"); time.sleep(0.6)
    check("prevent_wrapping is read as its inverse", "prevent_wrapping = true" in open(CONF).read())
    daemon.ctl("set", "settings.border", "enabled", "false"); time.sleep(0.8)
    check("border off: no border window", len(border_windows()) == 0, f"{owned()}")
    daemon.ctl("set", "settings.border", "enabled", "true"); time.sleep(0.8)
    daemon.ctl("focus", t); time.sleep(0.6)
    _, border = dump()
    check("border back on: one border window, around the focused window",
          len(border_windows()) == 1 and border.startswith("border: around"), border)

    def menubar():                   # the shown title, e.g. "1 2 3 4 5 7"
        daemon.ctl("dump"); time.sleep(0.3)
        line = [l for l in log().splitlines() if l.startswith("menu bar:")][-1]
        m = re.search(r'"([^"]*)"', line)
        # With several displays and shared workspaces the numbers come in groups: just the numbers.
        return " ".join(sorted((m[1] if m else line).replace("⏐", " ").split(), key=lambda x: int(x) if x.isdigit() else 0))
    daemon.ctl("set", "settings.ui.menu_bar", "persistent_workspaces", "5"); time.sleep(0.8)
    check("menu bar: workspaces 1-5 always shown, plus the active one (7)", menubar() == "1 2 3 4 5 7", menubar())
    daemon.ctl("set", "settings.ui.menu_bar", "persistent_workspaces", "0"); time.sleep(0.8)
    # Workspaces with windows, or showing on a display (from the dump), and nothing else.
    out = subprocess.run([daemon.BIN, "ctl", "dump"], capture_output=True, text=True).stdout
    if "workspaces: each display its own" in out:       # the menu bar shows the display in use's (the main one)
        main = re.search(r"(?m)^display (\d+) ", out)[1]
        floating = "\n".join(l for l in out.splitlines() if l.startswith("floating:"))
        section = out[out.index("\ndisplay "):].split("\ndisplay ")[1]           # the main display's lines
        out = "display " + section + "\n" + re.sub(r"\(workspace \d+ on (?!" + main + r"\))\d+\)", "", floating)
    expected = {int(n) for n in re.findall(r"(?m)^display \d+ \(.*?\)\s+workspace (\d+)", out)}
    expected |= {int(n) for n in re.findall(r"(?m)^\s+workspace (\d+) \(hidden\)", out)}
    expected |= {int(n) for n in re.findall(r"\(workspace (\d+) on \d+\)", out)}
    check("...0: back to workspaces with windows only", {int(n) for n in menubar().split()} == expected and 7 in expected,
          f"{menubar()} (expected {sorted(expected)})")

    # App rules, through the rules editor's save/delete (ctl rule).
    def rules():
        import re as _re
        m = _re.search(r"(?ms)^app_rules = \[(.*?)^\]", open(CONF).read())
        return [l.strip() for l in m[1].splitlines() if l.strip()] if m else []
    before_rules = rules()
    daemon.ctl("rule", "add", "app_name=helper", "title_regex=^probe-0$", "floating=true"); time.sleep(0.8)
    after_rules = rules()
    check("rule added: one more rule, the others (ax_role ones too) unchanged",
          len(after_rules) == len(before_rules) + 1 and after_rules[:-1] == before_rules
          and after_rules[-1] == '{ app_name = "helper", title_regex = "^probe-0$", floating = true },', f"{after_rules[-1:]}")
    cmd2 = f"{TMP}/b.cmd"; open(cmd2, "w").close()
    subprocess.Popen([f"{HERE}/helper", "1", cmd2], stdout=open(f"{TMP}/b.log", "w"), stderr=subprocess.STDOUT)
    wait(lambda: "READY" in open(f"{TMP}/b.log").read(), 5)
    (nb,) = [int(w) for w in re.findall(r"WIN idx=\d+ wid=(\d+)", open(f"{TMP}/b.log").read())]; ids.append(nb)
    check("...and applies: the new window opens floating", wait(lambda: re.search(rf"\+ window {nb} .*floating \(rule\)", log()) is not None, 4))
    daemon.ctl("rule", "delete", str(len(after_rules))); time.sleep(0.8)
    check("rule deleted: back to the rules there were", rules() == before_rules, f"{rules()[-1:]}")
    open(cmd2, "a").write("stop\n")

    # Shortcuts, through the shortcut editor's save/delete (ctl key).
    def keys_lines(): return [l for l in open(CONF).read().split("\n")]
    before = keys_lines()
    daemon.ctl("key", "set", "Meta+Ctrl+K", "move_focus", "left"); time.sleep(0.8)
    after = keys_lines()
    added = [l for l in after if l not in before]
    check("shortcut added: one new line, nothing else changed",
          added == ['"Meta + Ctrl + K" = { move_focus = "left" }'] and len(after) == len(before) + 1, f"{added}")
    mark = len(log())
    daemon.wmtool("press", 40, "cmd,ctrl"); time.sleep(0.5)
    check("...and pressing it runs it", re.search(r"\] [0-9:.]+ focus left[: →]", log()[mark:]) is not None, log()[mark:][-300:])
    daemon.ctl("focus", t); time.sleep(0.3)
    daemon.ctl("key", "set", "Meta+Ctrl+K", "switch_to_workspace", "3"); time.sleep(0.8)
    now = keys_lines()
    check("changed: the same line, new action", now.index('"Meta + Ctrl + K" = { switch_to_workspace = 2 }') == after.index(added[0])
          and len(now) == len(after), f"{[l for l in now if 'Ctrl + K' in l]}")
    w_line = next(i for i, l in enumerate(now) if '= "close_window"' in l)
    w_combo = now[w_line].split('"')[1]
    daemon.ctl("key", "set", w_combo.replace(" ", "").lower(), "toggle_stack"); time.sleep(0.8)
    now2 = keys_lines()
    check("an existing shortcut given a new action is replaced where it was",
          now2[w_line] == f'"{w_combo}" = "toggle_stack"' and len(now2) == len(now), now2[w_line])
    daemon.ctl("key", "set", w_combo.replace(" ", "").lower(), "close_window"); time.sleep(0.6)
    daemon.ctl("key", "delete", "Meta+Ctrl+K"); time.sleep(0.8)
    check("deleted: the file's shortcuts are as they were", keys_lines() == before)

    mark = len(log())
    daemon.ctl("settings"); time.sleep(1.2)
    layer0 = [w for w in owned() if w[1] == "0" and float(w[2]) > 0]
    check("the settings window opens", len(layer0) >= 1, f"{owned()}")
    check("...and isn't managed (no tile for it)", "+ window" not in log()[mark:])
    _, border = dump()
    check("...the border steps aside while Miter is active", border == "border: hidden", border)
    daemon.ctl("settings", "close"); time.sleep(1.2)        # hands the keyboard back by itself
    _, border = dump()
    check("closed: the border is back around the focused window", border.startswith("border: around"), border)
finally:
    for w in ids: daemon.ctl("close", w)
    time.sleep(0.8)
    open(cmd, "a").write("stop\n"); time.sleep(0.6)
    daemon.ctl("settings", "close")
    daemon.ctl("workspace", 1)
    daemon.restore_user_daemon()

failed = [n for n, ok in results if not ok]
print(f"\n{len(results) - len(failed)}/{len(results)} passed" + (f"; FAILED: {failed}" if failed else ""))
print(f"daemon log: {LOG}")
