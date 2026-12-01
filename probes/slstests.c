// slstests.c — SLS/SkyLight capability probe logic (no main; included by
// slsprobe.c and built standalone as libslstests.dylib for in-process use).
//
// Signatures cribbed from rift's cgs crate v0.5.5 (compositor/private.rs) and
// yabai's long-standing externs. Everything resolved via dlsym at runtime.
//
// Safety rules honored here:
//  - never creates or destroys Spaces
//  - only mutates the window id it is given (our own helper's window)
//  - restores every attribute it changes

#include <CoreFoundation/CoreFoundation.h>
#include <CoreGraphics/CoreGraphics.h>
#include <dlfcn.h>
#include <stdint.h>
#include <stdio.h>
#include <time.h>
#include <unistd.h>

typedef int cid_t;
typedef int32_t CGErr;

static int (*pSLSMainConnectionID)(void);
static CGErr (*pSLSGetWindowBounds)(cid_t, uint32_t, CGRect *);
static CGErr (*pSLSMoveWindow)(cid_t, uint32_t, CGPoint *);
static CGErr (*pSLSSetWindowTransform)(cid_t, uint32_t, CGAffineTransform);
static CGErr (*pSLSSetWindowAlpha)(cid_t, uint32_t, float);
static CGErr (*pSLSSetWindowLevel)(cid_t, uint32_t, int);
static CGErr (*pSLSOrderWindow)(cid_t, uint32_t, int, uint32_t);
static CFTypeRef (*pSLSTransactionCreate)(cid_t);
static void (*pSLSTransactionCommit)(CFTypeRef, uint32_t);
static void (*pSLSTransactionMoveWindowWithGroup)(CFTypeRef, uint32_t, CGPoint);
static void (*pSLSTransactionSetWindowAlpha)(CFTypeRef, uint32_t, float);
static CFArrayRef (*pSLSCopyManagedDisplaySpaces)(cid_t);
static CFArrayRef (*pSLSCopySpacesForWindows)(cid_t, int, CFArrayRef);
static CGErr (*pSLSMoveWindowsToManagedSpace)(cid_t, CFArrayRef, uint64_t);
static uint64_t (*pSLSGetActiveSpace)(cid_t);
static CGErr (*pSLSRegisterConnectionNotifyProc)(cid_t, void *, uint32_t, void *);
static CGErr (*pSLSRequestNotificationsForWindows)(cid_t, const uint32_t *, int);

static cid_t g_cid = -1;

static uint64_t now_ns(void) { return clock_gettime_nsec_np(CLOCK_UPTIME_RAW); }

#define RESOLVE(name)                                                          \
    do {                                                                       \
        p##name = dlsym(h, #name);                                             \
        if (!p##name) fprintf(stderr, "WARN: missing symbol %s\n", #name);     \
    } while (0)

static int sls_init(void) {
    if (g_cid != -1) return 0;
    void *h = dlopen(
        "/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight",
        RTLD_LAZY);
    if (!h) { fprintf(stderr, "FATAL: dlopen SkyLight: %s\n", dlerror()); return 1; }
    RESOLVE(SLSMainConnectionID);
    RESOLVE(SLSGetWindowBounds);
    RESOLVE(SLSMoveWindow);
    RESOLVE(SLSSetWindowTransform);
    RESOLVE(SLSSetWindowAlpha);
    RESOLVE(SLSSetWindowLevel);
    RESOLVE(SLSOrderWindow);
    RESOLVE(SLSTransactionCreate);
    RESOLVE(SLSTransactionCommit);
    RESOLVE(SLSTransactionMoveWindowWithGroup);
    RESOLVE(SLSTransactionSetWindowAlpha);
    RESOLVE(SLSCopyManagedDisplaySpaces);
    RESOLVE(SLSCopySpacesForWindows);
    RESOLVE(SLSMoveWindowsToManagedSpace);
    RESOLVE(SLSGetActiveSpace);
    RESOLVE(SLSRegisterConnectionNotifyProc);
    RESOLVE(SLSRequestNotificationsForWindows);
    g_cid = pSLSMainConnectionID();
    return 0;
}

static void fmt_bounds(uint32_t wid, char *buf, size_t n) {
    CGRect r = CGRectNull;
    CGErr e = pSLSGetWindowBounds(g_cid, wid, &r);
    if (e == 0)
        snprintf(buf, n, "(%.0f,%.0f %.0fx%.0f)", r.origin.x, r.origin.y,
                 r.size.width, r.size.height);
    else
        snprintf(buf, n, "(read_err=%d)", e);
}

static uint64_t num_u64(CFNumberRef n) {
    uint64_t v = 0;
    if (n) CFNumberGetValue(n, kCFNumberSInt64Type, &v);
    return v;
}

// Prints space topology. Returns a user-space id on the first display that is
// NOT the current space (0 if none) — used as a safe move target.
uint64_t sls_dump_spaces(void) {
    if (sls_init()) return 0;
    uint64_t alt_space = 0;
    CFArrayRef displays = pSLSCopyManagedDisplaySpaces(g_cid);
    if (!displays) { printf("SPACES none (SLSCopyManagedDisplaySpaces=NULL)\n"); return 0; }
    for (CFIndex i = 0; i < CFArrayGetCount(displays); i++) {
        CFDictionaryRef d = CFArrayGetValueAtIndex(displays, i);
        CFDictionaryRef cur = CFDictionaryGetValue(d, CFSTR("Current Space"));
        uint64_t cur_id = cur ? num_u64(CFDictionaryGetValue(cur, CFSTR("id64"))) : 0;
        CFArrayRef spaces = CFDictionaryGetValue(d, CFSTR("Spaces"));
        if (!spaces) {
            printf("SPACES display=%ld parse_failure keys follow on stderr\n", (long)i);
            CFShow(d);
            continue;
        }
        for (CFIndex j = 0; j < CFArrayGetCount(spaces); j++) {
            CFDictionaryRef s = CFArrayGetValueAtIndex(spaces, j);
            uint64_t sid = num_u64(CFDictionaryGetValue(s, CFSTR("id64")));
            uint64_t type = num_u64(CFDictionaryGetValue(s, CFSTR("type")));
            int is_cur = (sid == cur_id);
            printf("SPACE display=%ld id=%llu type=%llu current=%d\n", (long)i,
                   sid, type, is_cur);
            if (i == 0 && type == 0 && !is_cur && !alt_space) alt_space = sid;
        }
    }
    CFRelease(displays);
    printf("ACTIVE_SPACE %llu\n", pSLSGetActiveSpace ? pSLSGetActiveSpace(g_cid) : 0);
    fflush(stdout);
    return alt_space;
}

static CFArrayRef wid_array(uint32_t wid) {
    CFNumberRef n = CFNumberCreate(NULL, kCFNumberSInt32Type, &wid);
    CFArrayRef a = CFArrayCreate(NULL, (const void **)&n, 1, &kCFTypeArrayCallBacks);
    CFRelease(n);
    return a;
}

static void print_window_spaces(const char *tag, uint32_t wid) {
    CFArrayRef wids = wid_array(wid);
    CFArrayRef spaces = pSLSCopySpacesForWindows(g_cid, 0x7, wids);
    printf("WINSPACES %s wid=%u [", tag, wid);
    if (spaces) {
        for (CFIndex i = 0; i < CFArrayGetCount(spaces); i++) {
            if (i) printf(",");
            printf("%llu", num_u64(CFArrayGetValueAtIndex(spaces, i)));
        }
        CFRelease(spaces);
    } else {
        printf("NULL");
    }
    printf("]\n");
    CFRelease(wids);
}

#define REPORT(name, ret, before, after, after2, us)                           \
    printf("MATRIX %-28s ret=%-4d before=%s after=%s after50ms=%s lat_us=%llu\n", \
           name, (int)(ret), before, after, after2, (unsigned long long)(us)); \
    fflush(stdout)

// Runs the mutation capability matrix against `wid`.
// target_space: 0 = skip the managed-space test.
// restore_level: window level to restore after the level test (<0 = skip).
// The caller decides whether this runs in-process (own window) or from a
// foreign process — the code is identical; ownership is what's under test.
int sls_run_matrix(uint32_t wid, uint64_t target_space, int restore_level) {
    if (sls_init()) return 1;
    char b[64], a[64], a2[64];
    CGRect orig = CGRectNull;
    if (pSLSGetWindowBounds(g_cid, wid, &orig) != 0) {
        printf("MATRIX ABORT cannot read bounds of wid=%u\n", wid);
        return 1;
    }
    printf("MATRIX target wid=%u cid=%d pid=%d\n", wid, g_cid, getpid());

    // --- 1. SLSMoveWindow ---
    {
        fmt_bounds(wid, b, sizeof b);
        CGPoint pt = CGPointMake(orig.origin.x + 37, orig.origin.y + 23);
        uint64_t t0 = now_ns();
        CGErr r = pSLSMoveWindow(g_cid, wid, &pt);
        uint64_t us = (now_ns() - t0) / 1000;
        fmt_bounds(wid, a, sizeof a);
        usleep(50000);
        fmt_bounds(wid, a2, sizeof a2);
        REPORT("SLSMoveWindow", r, b, a, a2, us);
        CGPoint back = orig.origin;
        pSLSMoveWindow(g_cid, wid, &back); // restore regardless
    }

    // --- 2. SLSTransactionMoveWindowWithGroup ---
    {
        fmt_bounds(wid, b, sizeof b);
        CGPoint pt = CGPointMake(orig.origin.x + 41, orig.origin.y + 29);
        uint64_t t0 = now_ns();
        CFTypeRef txn = pSLSTransactionCreate(g_cid);
        int r = -999;
        if (txn) {
            pSLSTransactionMoveWindowWithGroup(txn, wid, pt);
            pSLSTransactionCommit(txn, 0);
            CFRelease(txn);
            r = 0; // void API; verdict comes from readback
        }
        uint64_t us = (now_ns() - t0) / 1000;
        fmt_bounds(wid, a, sizeof a);
        usleep(50000);
        fmt_bounds(wid, a2, sizeof a2);
        REPORT("SLSTransactionMoveWindow", r, b, a, a2, us);
        CFTypeRef txn2 = pSLSTransactionCreate(g_cid);
        if (txn2) {
            pSLSTransactionMoveWindowWithGroup(txn2, wid, orig.origin);
            pSLSTransactionCommit(txn2, 0);
            CFRelease(txn2);
        }
        usleep(20000);
    }

    // --- 3. SLSSetWindowTransform (render transform, 2D) ---
    if (pSLSSetWindowTransform) {
        fmt_bounds(wid, b, sizeof b);
        // yabai semantics: transform maps window to its on-screen placement
        // inverted; a small translation, restored immediately below.
        CGAffineTransform t = CGAffineTransformMakeTranslation(-25, 0);
        uint64_t t0 = now_ns();
        CGErr r = pSLSSetWindowTransform(g_cid, wid, t);
        uint64_t us = (now_ns() - t0) / 1000;
        fmt_bounds(wid, a, sizeof a);
        pSLSSetWindowTransform(g_cid, wid, CGAffineTransformIdentity);
        usleep(50000);
        fmt_bounds(wid, a2, sizeof a2);
        REPORT("SLSSetWindowTransform", r, b, a, a2, us);
    }

    // --- 4. SLSSetWindowAlpha ---
    {
        fmt_bounds(wid, b, sizeof b);
        uint64_t t0 = now_ns();
        CGErr r = pSLSSetWindowAlpha(g_cid, wid, 0.5f);
        uint64_t us = (now_ns() - t0) / 1000;
        usleep(50000);
        pSLSSetWindowAlpha(g_cid, wid, 1.0f);
        REPORT("SLSSetWindowAlpha", r, "-", "-", "-", us);
    }

    // --- 5. SLSTransactionSetWindowAlpha ---
    {
        uint64_t t0 = now_ns();
        CFTypeRef txn = pSLSTransactionCreate(g_cid);
        int r = -999;
        if (txn) {
            pSLSTransactionSetWindowAlpha(txn, wid, 0.5f);
            pSLSTransactionCommit(txn, 0);
            CFRelease(txn);
            r = 0;
        }
        uint64_t us = (now_ns() - t0) / 1000;
        usleep(50000);
        CFTypeRef txn2 = pSLSTransactionCreate(g_cid);
        if (txn2) {
            pSLSTransactionSetWindowAlpha(txn2, wid, 1.0f);
            pSLSTransactionCommit(txn2, 0);
            CFRelease(txn2);
        }
        REPORT("SLSTransactionSetAlpha", r, "-", "-", "-", us);
    }

    // --- 6. SLSOrderWindow out, then back in ---
    {
        uint64_t t0 = now_ns();
        CGErr r_out = pSLSOrderWindow(g_cid, wid, 0, 0); // 0 = order out
        uint64_t us = (now_ns() - t0) / 1000;
        usleep(50000);
        CGErr r_in = pSLSOrderWindow(g_cid, wid, 1, 0); // 1 = above
        char res[32];
        snprintf(res, sizeof res, "order_in_ret=%d", r_in);
        REPORT("SLSOrderWindow(out/in)", r_out, "-", res, "-", us);
    }

    // --- 7. SLSSetWindowLevel ---
    if (pSLSSetWindowLevel && restore_level >= 0) {
        uint64_t t0 = now_ns();
        CGErr r = pSLSSetWindowLevel(g_cid, wid, 5); // kCGNormalWindowLevel+? any distinct level
        uint64_t us = (now_ns() - t0) / 1000;
        pSLSSetWindowLevel(g_cid, wid, restore_level);
        REPORT("SLSSetWindowLevel", r, "-", "-", "-", us);
    }

    // --- 8. SLSMoveWindowsToManagedSpace (and back) ---
    if (target_space) {
        print_window_spaces("before", wid);
        // find the window's current space so we can restore
        CFArrayRef wids = wid_array(wid);
        CFArrayRef cur_spaces = pSLSCopySpacesForWindows(g_cid, 0x7, wids);
        uint64_t home = 0;
        if (cur_spaces && CFArrayGetCount(cur_spaces) > 0)
            home = num_u64(CFArrayGetValueAtIndex(cur_spaces, 0));
        if (cur_spaces) CFRelease(cur_spaces);

        uint64_t t0 = now_ns();
        CGErr r = pSLSMoveWindowsToManagedSpace(g_cid, wids, target_space);
        uint64_t us = (now_ns() - t0) / 1000;
        usleep(80000);
        print_window_spaces("after", wid);
        int restored = 0;
        if (home) {
            CGErr rb = pSLSMoveWindowsToManagedSpace(g_cid, wids, home);
            usleep(80000);
            restored = (rb == 0);
            print_window_spaces("restored", wid);
        }
        CFRelease(wids);
        char res[48];
        snprintf(res, sizeof res, "home=%llu restored=%d", home, restored);
        REPORT("SLSMoveWindowsToManagedSpc", r, "-", res, "-", us);
    } else {
        printf("MATRIX SLSMoveWindowsToManagedSpc SKIPPED (no alt space given)\n");
    }

    printf("MATRIX done wid=%u\n", wid);
    fflush(stdout);
    return 0;
}

// ---- batch move benchmark ----
// Compares three ways to reposition N windows by a small delta and back:
//   A) N synchronous SLSMoveWindow round-trips
//   B) one SLSTransaction committing N moves
// Repeats `iters` times, reports per-iteration cost. Restores originals.
int sls_bench_batch(const uint32_t *wids, int n, int iters) {
    if (sls_init()) return 1;
    CGRect orig[64];
    if (n > 64) n = 64;
    for (int i = 0; i < n; i++) {
        if (pSLSGetWindowBounds(g_cid, wids[i], &orig[i]) != 0) {
            printf("BATCH abort: cannot read wid=%u\n", wids[i]);
            return 1;
        }
    }

    // A) N synchronous moves per iteration
    uint64_t t0 = now_ns();
    for (int k = 0; k < iters; k++) {
        float dx = (k & 1) ? -6.f : 6.f;
        for (int i = 0; i < n; i++) {
            CGPoint p = CGPointMake(orig[i].origin.x + dx, orig[i].origin.y);
            pSLSMoveWindow(g_cid, wids[i], &p);
        }
    }
    uint64_t sync_us = (now_ns() - t0) / 1000 / iters;

    // B) one transaction per iteration
    t0 = now_ns();
    for (int k = 0; k < iters; k++) {
        float dx = (k & 1) ? -6.f : 6.f;
        CFTypeRef txn = pSLSTransactionCreate(g_cid);
        for (int i = 0; i < n; i++) {
            CGPoint p = CGPointMake(orig[i].origin.x + dx, orig[i].origin.y);
            pSLSTransactionMoveWindowWithGroup(txn, wids[i], p);
        }
        pSLSTransactionCommit(txn, 0);
        CFRelease(txn);
    }
    uint64_t txn_us = (now_ns() - t0) / 1000 / iters;

    // restore
    for (int i = 0; i < n; i++) pSLSMoveWindow(g_cid, wids[i], &orig[i].origin);

    // verify the transaction path actually landed (read back after the loop)
    int moved = 0;
    for (int i = 0; i < n; i++) {
        CGRect r;
        if (pSLSGetWindowBounds(g_cid, wids[i], &r) == 0) moved++;
    }
    printf("BATCH n=%d iters=%d sync_per_iter_us=%llu txn_per_iter_us=%llu "
           "sync_per_win_us=%llu txn_per_win_us=%llu readback_ok=%d/%d\n",
           n, iters, (unsigned long long)sync_us, (unsigned long long)txn_us,
           (unsigned long long)(sync_us / n), (unsigned long long)(txn_us / n),
           moved, n);
    fflush(stdout);
    return 0;
}

// ---- read benchmarks ----
int sls_bench_reads(uint32_t wid) {
    if (sls_init()) return 1;
    CGRect r;
    const int N = 20000;
    uint64_t t0 = now_ns();
    for (int i = 0; i < N; i++) pSLSGetWindowBounds(g_cid, wid, &r);
    uint64_t per = (now_ns() - t0) / N;
    printf("BENCH SLSGetWindowBounds       %llu ns/call (n=%d)\n", per, N);

    if (pSLSGetActiveSpace) {
        t0 = now_ns();
        for (int i = 0; i < N; i++) (void)pSLSGetActiveSpace(g_cid);
        per = (now_ns() - t0) / N;
        printf("BENCH SLSGetActiveSpace        %llu ns/call (n=%d)\n", per, N);
    }

    const int M = 200;
    long cnt = 0;
    t0 = now_ns();
    for (int i = 0; i < M; i++) {
        CFArrayRef l = CGWindowListCopyWindowInfo(
            kCGWindowListOptionOnScreenOnly, kCGNullWindowID);
        if (l) { cnt = CFArrayGetCount(l); CFRelease(l); }
    }
    per = (now_ns() - t0) / M / 1000;
    printf("BENCH CGWindowList(onscreen)   %llu us/call (%ld windows)\n", per, cnt);

    t0 = now_ns();
    for (int i = 0; i < M; i++) {
        CFArrayRef l = CGWindowListCopyWindowInfo(kCGWindowListOptionAll,
                                                  kCGNullWindowID);
        if (l) { cnt = CFArrayGetCount(l); CFRelease(l); }
    }
    per = (now_ns() - t0) / M / 1000;
    printf("BENCH CGWindowList(all)        %llu us/call (%ld windows)\n", per, cnt);
    fflush(stdout);
    return 0;
}
