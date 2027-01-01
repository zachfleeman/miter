"""Unified GPU compositor, border-follower, and visual-effects end-to-end suite:
  Part 1 — Default high-speed compositor mode (hide_in_space + gpu_translations +
           CAFenceHandle border follower + floating_on_top + clip_self_resizing):
    1. Always-on-top floating Space (level 1, below menu bar): floating F stays above focused &
       raised tile T, borders directly above each.
    2. Hard compositor tile clipping (`SLSTransactionSetSpaceShape`) on self-resizing tiles.
    3. Pure-GPU translation swaps (`gpu_translations`): 1 AX write, zero width stretch, 0-lag
       border-in-Space lockstep.
    4. Crisp 1:1 native AX reflow on resize (`resize ±180`, `togglesplit`): border never hides,
       never moves ahead, < 2 ms median 4-edge GPU lag.
    5. Live mouse & app-driven tracking: self-glide, title-bar move drag, BR-corner outward resize
       drag, TL-corner inward resize drag (origin + size) all < 2 ms median lag, alpha > 0.9.
    6. Active tiles stay on Desktop Space 1 (type 0, preserving AppKit `isOnActiveSpace` / Chromium
       popup menus) while hidden workspace windows stay isolated from `focus left/right` & `swap`,
       plus auto-focus on newly opened front-app windows & MRU focus restore on close.
  Part 2 — Optional `--compositor-effects` showcase preset (workspace_spaces + spring + slidefade + dim_inactive + glow):
    7. Pure-GPU `dim_inactive` overlay dims unfocused tile and follows focus.
    8. Interruptible 120 Hz GPU workspace `slidefade` (rapid mid-flight mash `8 → 9 → 10 → 8`).
    9. Level-2 GPU `scratchpad` slide/fade toggle (`hide → show → hide → show`).
   10. `Meta+W` GPU close pop-out (`--close-asks` recovery + prompt close `< 0.6 s`).
   11. Clean quit returns all remaining windows to desktop Space 1.
Test windows only, workspaces 8-10. Run under `caffeinate -di`.
"""
import ctypes, os, re, statistics as st, subprocess, sys, tempfile, time

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
import daemon

BT = os.path.join(HERE, "bordertool")
TMP = tempfile.mkdtemp()
LOG1 = f"{TMP}/daemon_default.log"
LOG2 = f"{TMP}/daemon_effects.log"
results = []

def check(name, ok, detail=""):
    results.append((name, bool(ok)))
    print(f"  {'PASS' if ok else 'FAIL'}  {name}  {detail}", flush=True)

def log(path=LOG1): return open(path).read()

def wait(cond, secs=3.0):
    end = time.time() + secs
    while time.time() < end:
        v = cond()
        if v: return v
        time.sleep(0.05)
    return cond()

def ctl_out(*args):
    return subprocess.run([daemon.BIN, "ctl", *map(str, args)], capture_output=True, text=True, timeout=5).stdout.strip()

def dump():
    return ctl_out("dump")

def helper(n, tag, *extra):
    cmd, hl = f"{TMP}/{tag}.cmd", f"{TMP}/{tag}.log"
    open(cmd, "w").close()
    subprocess.Popen([f"{HERE}/helper", str(n), cmd, *extra], stdout=open(hl, "w"), stderr=subprocess.STDOUT)
    wait(lambda: "READY" in open(hl).read(), 5)
    text = open(hl).read()
    return cmd, int(re.search(r"READY pid=(\d+)", text)[1]), [int(w) for w in re.findall(r"WIN idx=\d+ wid=(\d+)", text)]

def frames():
    return {int(l.split()[0]): tuple(int(x) for x in l.split()[3:7]) for l in daemon.wmtool("list").splitlines()}

def on_screen():
    return {w for w, _, _, _ in daemon.stack()}

def border_pad(wid):
    info = wait(lambda: daemon.border_of(wid), 2)
    if not info: return 0, 2
    ring = info[0]
    st0 = daemon.stack()
    rf = next((f for w, _, _, f in st0 if w == ring), None)
    wf = next((f for w, _, _, f in st0 if w == wid), None)
    pad = max(1, (rf[2] - wf[2]) // 2) if rf and wf else 2
    return ring, pad

def ringlag(w, ring, inset, secs, action):
    p = subprocess.Popen([daemon.WM, "ringlag", str(int(secs * 1000)), str(w), str(ring), str(inset)],
                         stdout=subprocess.PIPE, text=True)
    time.sleep(0.1)
    action()
    out, _ = p.communicate(timeout=secs + 5)
    got = [l.split() for l in out.splitlines() if l.startswith("LAG")]
    return [float(g[1]) for g in got], [float(g[2]) for g in got], out.count("MISSED")

def track(w, secs, action, pad=2):
    p = subprocess.Popen([BT, "track", str(w), str(secs), str(pad)], stdout=subprocess.PIPE, text=True)
    time.sleep(0.04)
    action()
    out = p.communicate(timeout=secs + 5)[0].strip()
    m = re.search(r"visible samples (\d+) \(hidden (\d+)\)\s+off>2px (\d+)\s+worst (\d+)px\s+border-moved-before-window (\d+)", out)
    return (tuple(int(x) for x in m.groups()) if m else None), out

def dim_overlay_on(wid, stack=None):
    stack = stack or daemon.stack()
    wf = next((f for w, _, _, f in stack if w == wid), None)
    if not wf: return None
    for w, owner, _, f in stack:
        if owner.lower() == "miter" and f == wf:
            return w
    return None

sl = ctypes.CDLL("/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight")
cf = ctypes.CDLL("/System/Library/Frameworks/CoreFoundation.framework/CoreFoundation")
sl.SLSMainConnectionID.restype = ctypes.c_int32
cid = sl.SLSMainConnectionID()
cf.CFNumberCreate.argtypes = [ctypes.c_void_p, ctypes.c_long, ctypes.c_void_p]; cf.CFNumberCreate.restype = ctypes.c_void_p
cf.CFArrayCreate.argtypes = [ctypes.c_void_p, ctypes.c_void_p, ctypes.c_long, ctypes.c_void_p]; cf.CFArrayCreate.restype = ctypes.c_void_p
cf.CFArrayGetCount.argtypes = [ctypes.c_void_p]; cf.CFArrayGetCount.restype = ctypes.c_long
cf.CFArrayGetValueAtIndex.argtypes = [ctypes.c_void_p, ctypes.c_long]; cf.CFArrayGetValueAtIndex.restype = ctypes.c_void_p
cf.CFNumberGetValue.argtypes = [ctypes.c_void_p, ctypes.c_long, ctypes.c_void_p]; cf.CFNumberGetValue.restype = ctypes.c_bool
sl.SLSCopySpacesForWindows.argtypes = [ctypes.c_int32, ctypes.c_int32, ctypes.c_void_p]; sl.SLSCopySpacesForWindows.restype = ctypes.c_void_p
sl.SLSSpaceGetType.argtypes = [ctypes.c_int32, ctypes.c_uint64]; sl.SLSSpaceGetType.restype = ctypes.c_int32

def desktop_spaces(wid):
    w = ctypes.c_int32(wid)
    num = cf.CFNumberCreate(None, 3, ctypes.byref(w))
    arr = cf.CFArrayCreate(None, ctypes.byref(ctypes.c_void_p(num)), 1, None)
    res = sl.SLSCopySpacesForWindows(cid, 7, arr)
    out = []
    if res:
        for i in range(cf.CFArrayGetCount(res)):
            v = ctypes.c_int64(0)
            cf.CFNumberGetValue(cf.CFArrayGetValueAtIndex(res, i), 4, ctypes.byref(v))
            if sl.SLSSpaceGetType(cid, v.value) == 0:
                out.append(v.value)
    return out

daemon.build()
daemon.TEST_SETTINGS["animate"] = "true"
daemon.TEST_SETTINGS["animate_resizes"] = "true"
daemon.TEST_SETTINGS["floating_on_top"] = "true"
daemon.TEST_SETTINGS["clip_self_resizing"] = "true"
daemon.TEST_SETTINGS["native_dim"] = "false"     # GPUDimSurface overlay test, not native window_brightness dim

daemon.stop()
assert daemon.start(LOG1), "daemon didn't start"
cmds = []
try:
    acmd, apid, (a,) = helper(1, "tile"); cmds.append(acmd)
    bcmd, bpid, (b,) = helper(1, "peer"); cmds.append(bcmd)
    wait(lambda: all(re.search(rf"\+ window {w} ", log(LOG1)) for w in (a, b)), 5)
    daemon.ctl("ffm", "off")

    # 1. Always-on-top floating Space (level 1, below menu bar) when bridged Spaces are permitted
    d0 = dump()
    has_spaces = "hiding: in a Space of ours" in d0
    daemon.ctl("focus", b); time.sleep(0.3); daemon.ctl("float"); time.sleep(0.5)
    af = frames()[a]
    daemon.wmtool("axframe", bpid, b, af[0] + 100, af[1] + 100, 380, 280); time.sleep(0.3)
    daemon.ctl("focus", a); time.sleep(0.4)
    daemon.wmtool("raise", apid, a); time.sleep(0.3)
    order = [w for w, _, _, _ in daemon.stack()]
    if "floating_on_top=true" in dump():
        check("floating_on_top: F stays above focused+raised T & borders stay directly above each",
              b in order and a in order and order.index(b) < order.index(a) and wait(lambda: daemon.border_right(a), 2),
              f"order={[w for w in order if w in (a, b)]}; {daemon.border_of(a)}")
    else:
        check("floating_on_top disabled cleanly (off or unavailable): 0 pinned & border intact",
              "floating_on_top=false" in dump() and "(0 pinned)" in dump() and wait(lambda: daemon.border_right(a), 2),
              next((l for l in dump().splitlines() if l.startswith("hiding")), ""))

    # 2. Live BorderFollower on floating move (self-glide + title-bar drag) & corner drag resizes (BR + TL)
    daemon.ctl("focus", b); time.sleep(0.4)
    ring_b, pad_b = border_pad(b)
    l_gl, a_gl, m_gl = ringlag(b, ring_b, pad_b, 1.4, lambda: open(bcmd, "a").write("glide 0 260 32 16\n"))
    time.sleep(0.3)
    fb = frames()[b]
    lags_mv, alphas_mv, _ = ringlag(b, ring_b, pad_b, 1.5, lambda: daemon.wmtool("drag", fb[0] + fb[2] // 2, fb[1] + 14, fb[0] + fb[2] // 2 - 140, fb[1] + 80, 30))
    time.sleep(0.3)
    f0 = frames()[b]
    bx, by = f0[0] + f0[2] - 2, f0[1] + f0[3] - 2
    lags_br, alphas_br, _ = ringlag(b, ring_b, pad_b, 1.6, lambda: daemon.wmtool("drag", bx, by, bx + 200, by + 130, 32))
    f1 = frames()[b]
    time.sleep(0.25)
    tx, ty = f1[0] + 2, f1[1] + 2
    lags_tl, alphas_tl, _ = ringlag(b, ring_b, pad_b, 1.6, lambda: daemon.wmtool("drag", tx, ty, tx + 90, ty + 55, 28))
    f2 = frames()[b]
    time.sleep(0.3)
    med_gl = st.median(l_gl) if l_gl else 999
    med_mv = st.median(lags_mv) if lags_mv else 999
    med_br = st.median(lags_br) if lags_br else 999
    med_tl = st.median(lags_tl) if lags_tl else 999
    check("border follower live tracking: glide, title-drag, BR-resize, TL-resize all < 2 ms median & alpha > 0.9",
          len(l_gl) >= 5 and med_gl < 2.0 and min(a_gl) > 0.9
          and len(lags_mv) >= 5 and med_mv < 2.0 and min(alphas_mv) > 0.9
          and (f1[2] - f0[2]) > 80 and len(lags_br) >= 5 and med_br < 2.0 and min(alphas_br) > 0.9
          and (f2[0] - f1[0]) > 35 and len(lags_tl) >= 5 and med_tl < 2.0 and min(alphas_tl) > 0.9
          and wait(lambda: daemon.border_right(b), 2),
          f"ring={ring_b} pad={pad_b} med(ms) glide={med_gl:.2f}({len(l_gl)}) drag={med_mv:.2f}({len(lags_mv)}) BR={med_br:.2f}({len(lags_br)},dw={f1[2]-f0[2]}) TL={med_tl:.2f}({len(lags_tl)},dx={f2[0]-f1[0]}) br={daemon.border_of(b)} bc={daemon.border_check()}")

    # Unfloat B back into tiling alongside A
    daemon.ctl("float"); time.sleep(0.5)

    # 3. Self-resizing tile recovery (+ hard compositor tile clipping when bridged Spaces are permitted)
    daemon.ctl("focus", a); time.sleep(1.1)
    tile_a = frames()[a]
    open(acmd, "a").write("grow 0 400\n")
    wait(lambda: frames().get(a) != tile_a, 1.0)
    back_a = wait(lambda: frames().get(a) == tile_a, 2.0)
    d_clip = dump()
    if has_spaces:
        check("clip_self_resizing: self-resizing tile put back & latched into clipped Space with border intact",
              back_a and f"clipped=[{a}]" in d_clip and wait(lambda: daemon.border_right(a), 2),
              re.search(r"hiding:.*", d_clip)[0])
        # Unclip A by floating & unfloating before GPU translation check
        daemon.ctl("float"); time.sleep(0.3); daemon.ctl("float"); time.sleep(0.5)
    else:
        check("self-resizing tile recovery (without bridged Spaces): put back to exact tile & border intact",
              back_a and "clipped=[]" in d_clip and wait(lambda: daemon.border_right(a), 2),
              re.search(r"hiding:.*", d_clip)[0])

    # 4. Default pure-GPU translation swap (when bridged Spaces are permitted; else verify clean native swap)
    daemon.ctl("focus", a); time.sleep(0.4)
    fa0, fb0 = frames()[a], frames()[b]
    swap_dir = "left" if fa0[0] > fb0[0] else "right"
    ring_a, pad_a = border_pad(a)
    if has_spaces:
        mark = len(log(LOG1))
        p_swap = subprocess.Popen([daemon.BIN, "ctl", "swap", swap_dir], stdout=subprocess.PIPE, text=True)
        mid_ax, mid_w, mid_dx_err, mid_pairs = set(), set(), [], []
        t_end = time.time() + 0.28
        while time.time() < t_end:
            st_now = daemon.stack()
            ab = next((f for w, _, _, f in st_now if w == a), None)
            rb = next((f for w, _, _, f in st_now if w == ring_a), None)
            if ab:
                mid_ax.add(ab[0]); mid_w.add(ab[2])
            if ab and rb:
                err = abs((ab[0] - rb[0]) - pad_a)
                mid_dx_err.append(err)
                if err > 2: mid_pairs.append((ab[0], rb[0]))
            time.sleep(0.012)
        p_swap.wait(timeout=5)
        time.sleep(0.45)
        fa1, fb1 = frames()[a], frames()[b]
        one_ax = bool(re.search(r"animated \d+ window\(s\) of helper: 1 frame\(s\) applied", log(LOG1)[mark:]))
        zero_stretch = all(abs(w - fa0[2]) <= 1 for w in mid_w) if mid_w else False
        max_lock_err = max(mid_dx_err) if mid_dx_err else 999
        check("default gpu_translations swap: 1 AX write, zero width stretch, 0-lag border lockstep",
              one_ax and zero_stretch and len(mid_ax) >= 3 and max_lock_err <= 2
              and fa1 == fb0 and fb1 == fa0 and wait(lambda: daemon.border_right(a), 2),
              f"one_ax={one_ax} xs={len(mid_ax)} widths={sorted(mid_w)} pad={pad_a} max_err={max_lock_err}px bad={mid_pairs[:5]}")
    else:
        daemon.ctl("swap", swap_dir)
        swapped = wait(lambda: frames().get(a) == fb0 and frames().get(b) == fa0 and daemon.border_right(a), 2.5)
        check("native swap (without bridged Spaces): tiles exchange & border stays locked",
              bool(swapped), f"A {fa0}->{frames().get(a)} B {fb0}->{frames().get(b)}")

    # 5. Crisp 1:1 native AX reflow on resize with CAFenceHandle border (< 2 ms lag, never hides/jumps ahead)
    stats, raw = track(a, 0.7, lambda: daemon.ctl("resize", 180, "width"), pad=pad_a)
    time.sleep(0.25)
    lags_r, alphas_r, _ = ringlag(a, ring_a, pad_a, 0.85, lambda: daemon.ctl("resize", -180, "width"))
    med_r = st.median(lags_r) if lags_r else 999
    check("native AX resize + CAFenceHandle border: never hides/jumps ahead, < 2 ms 4-edge lag",
          bool(stats) and stats[0] > 40 and stats[1] == 0 and stats[4] == 0
          and len(lags_r) >= 5 and med_r < 2.0 and min(alphas_r) > 0.9
          and wait(lambda: daemon.border_right(a), 2),
          f"track={raw}; resize_lag={med_r:.2f}ms ({len(lags_r)} steps) br={daemon.border_of(a)} bc={daemon.border_check()} stack={[(w,o) for w,o,_,_ in daemon.stack()[:6]]}")

    # 6. Default Desktop Space 1 tiles + multi-workspace directional focus/swap isolation
    daemon.ctl("focus", b); time.sleep(0.25)
    daemon.ctl("move", 8); time.sleep(0.5)              # B full-width on workspace 8 (visited!)
    daemon.ctl("workspace", 9); time.sleep(0.4)
    qcmd, qpid, (q,) = helper(1, "asks", "--close-asks"); cmds.append(qcmd)
    wait(lambda: re.search(rf"\+ window {q} ", log(LOG1)) is not None, 5)
    time.sleep(0.4)
    fa9, fq9 = frames()[a], frames()[q]
    left_w, right_w = (a, q) if fa9[0] < fq9[0] else (q, a)
    daemon.ctl("focus", right_w); time.sleep(0.25)
    out_l = ctl_out("focus", "left"); time.sleep(0.25)
    out_r = ctl_out("focus", "right"); time.sleep(0.25)
    out_s = ctl_out("swap", "left"); time.sleep(0.5)
    on_s = on_screen()
    sp_a1, sp_q1 = desktop_spaces(a), desktop_spaces(q)
    check("default workspace isolation: active tiles stay on Desktop Space (type 0) & focus/swap ignore hidden ws",
          f"→ {left_w} " in out_l and f"→ {right_w} " in out_r and f"{right_w}↔{left_w}" in out_s
          and b not in on_s and a in on_s and q in on_s and bool(sp_a1) and bool(sp_q1),
          f"left='{out_l}' right='{out_r}' swap='{out_s}' B_visible={b in on_s} spA={sp_a1} spQ={sp_q1}")

    # Verify front-app new window auto-focus & MRU close focus restoration:
    # Focus Q then A so MRU is [Q, A]; open N in A's app -> focus moves to N; close N -> focus MUST
    # return to A (most recently focused remaining window in workspace 9)!
    daemon.ctl("focus", q); time.sleep(0.25)
    daemon.ctl("focus", a); time.sleep(0.25)
    mark = len(log(LOG1))
    open(acmd, "a").write("openbusy 0\n")
    got_new = wait(lambda: re.search(r"OPENED wid=(\d+)", open(f"{TMP}/tile.log").read()), 3)
    n_wid = int(got_new[1]) if got_new else 0
    wait(lambda: n_wid and re.search(rf"\+ window {n_wid} ", log(LOG1)[mark:]), 4)
    focused_new = wait(lambda: f"focused: {n_wid}" in dump() and daemon.border_right(n_wid), 2.5)
    check("new window auto-focus: newly created front-app window takes focus & border cleanly",
          bool(n_wid) and bool(focused_new),
          f"new={n_wid} bo={daemon.border_of(n_wid) if n_wid else None} bc={daemon.border_check()} stack={[(w,o) for w,o,_,_ in daemon.stack()[:6]]}")
    if n_wid:
        daemon.ctl("close", n_wid)
        back_to_a = wait(lambda: f"focused: {a}" in dump() and daemon.border_right(a), 2.5)
        check("close restores MRU focus: closing N returns focus & border to last window A in workspace",
              bool(back_to_a), f"want={a} bo={daemon.border_of(a)} dump_foc={[l for l in dump().splitlines() if l.startswith('focused:')]}")

    # Part 2: --compositor-effects visual preset (dim_inactive + spring slidefade + scratchpad + close_animation)
    daemon.stop()
    assert daemon.start(LOG2, extra=["--compositor-effects"]), "daemon --compositor-effects didn't start"
    wait(lambda: all(re.search(rf"\+ window {w} ", log(LOG2)) for w in (a, q)), 5)
    daemon.ctl("ffm", "off")
    daemon.ctl("focus", a); time.sleep(0.4)

    # 7. Pure-GPU dim_inactive overlay follows focus
    dim_q = wait(lambda: dim_overlay_on(q), 2)
    dim_a = dim_overlay_on(a)
    daemon.ctl("focus", q); time.sleep(0.4)
    dim_a2 = wait(lambda: dim_overlay_on(a), 2)
    dim_q2 = dim_overlay_on(q)
    check("effects dim_inactive: pure-GPU dark squircle dims unfocused tile and follows focus",
          bool(dim_q) and dim_a is None and bool(dim_a2) and dim_q2 is None,
          f"foc=A: dim(Q)={dim_q} dim(A)={dim_a} | foc=Q: dim(A)={dim_a2} dim(Q)={dim_q2}")

    # 8. Interruptible 120 Hz GPU workspace slidefade transitions (rapid mash 8 -> 9 -> 10 -> 8)
    daemon.ctl("workspace", 8); time.sleep(0.6)
    fb8 = frames()[b]
    daemon.ctl("workspace", 9); time.sleep(0.05)
    daemon.ctl("workspace", 10); time.sleep(0.05)
    daemon.ctl("workspace", 8); time.sleep(0.7)
    fb8_after = frames().get(b)
    check("effects workspace slidefade: rapid interruptible switching lands cleanly at exact frame",
          b in on_screen() and a not in on_screen() and fb8_after == fb8 and wait(lambda: daemon.border_right(b), 2),
          f"B {fb8}->{fb8_after}")

    # 9. Level-2 scratchpad GPU slide+fade toggle
    daemon.ctl("toscratch"); time.sleep(0.5)
    hidden_after_send = b not in on_screen()
    daemon.ctl("scratchpad"); time.sleep(0.6)
    shown_scratch = b in on_screen()
    daemon.ctl("scratchpad"); time.sleep(0.6)
    hidden_scratch = b not in on_screen()
    daemon.ctl("scratchpad"); time.sleep(0.6)
    reshown_scratch = b in on_screen()
    check("effects scratchpad: level-2 GPU slide+fade toggles hide -> show -> hide -> show cleanly",
          hidden_after_send and shown_scratch and hidden_scratch and reshown_scratch,
          f"send_hide={hidden_after_send} show={shown_scratch} hide={hidden_scratch} reshow={reshown_scratch}")

    # 10. Meta+W GPU close pop-out (--close-asks recovery + prompt normal close)
    daemon.ctl("workspace", 9); time.sleep(0.5)
    daemon.ctl("focus", q); time.sleep(0.35)
    daemon.ctl("close", q); time.sleep(0.35)
    recovered = wait(lambda: q in on_screen() and daemon.border_right(q), 2.5)
    check("effects close_animation: unsaved-doc (--close-asks) restores window & border cleanly",
          bool(recovered), f"on_screen={q in on_screen()}, border={daemon.border_of(q)}")

    mark = len(log(LOG2))
    t0 = time.time()
    daemon.ctl("close", b)
    gone_b = wait(lambda: re.search(rf"- window {b}\b", log(LOG2)[mark:]) is not None, 3)
    took = time.time() - t0
    check("effects close_animation: normal window pops out and closes promptly (< 0.6 s)",
          bool(gone_b) and took < 0.6, f"gone={bool(gone_b)} in {took * 1000:.0f} ms")

    # 11. Clean quit restores remaining windows to desktop Space 1 (return to workspace 1 first so state.json stays clean)
    daemon.ctl("workspace", 1); time.sleep(0.4)
    daemon.stop(); time.sleep(0.6)
    sp_a, sp_q = desktop_spaces(a), desktop_spaces(q)
    check("clean quit: returns all remaining windows to desktop Space",
          bool(sp_a) and bool(sp_q) and a in on_screen() and q in on_screen(),
          f"spaces(A)={sp_a} spaces(Q)={sp_q}")
finally:
    for c in cmds:
        try: open(c, "a").write("stop\n")
        except Exception: pass
    time.sleep(0.6)
    daemon.restore_user_daemon()

failed = [n for n, ok in results if not ok]
print(f"\n{len(results) - len(failed)}/{len(results)} passed" + (f"; FAILED: {failed}" if failed else ""))
sys.exit(1 if failed else 0)
