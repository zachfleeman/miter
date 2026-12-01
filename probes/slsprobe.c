// slsprobe — CLI driver for the SLS capability matrix and measurements.
//
//   slsprobe spaces                      dump space topology
//   slsprobe reads <wid>                 read-path benchmarks
//   slsprobe matrix <wid> [alt_space] [restore_level]
//                                        mutation matrix vs a FOREIGN window
//   slsprobe notify <wid> [wid...]      log SLS window notifications w/ timestamps
//   slsprobe watch <ms> <wid> [wid...]  poll bounds @0.5ms, log transitions

#include "slstests.c"

struct notify_ctx { uint32_t event; };

static void notify_cb(uint32_t ev, void *data, size_t len, void *ctx,
                      cid_t cid) {
    (void)ctx; (void)cid;
    printf("EVT t=%llu type=%u len=%zu", now_ns(), ev, len);
    const uint8_t *b = data;
    size_t n = len < 24 ? len : 24;
    if (b && n) {
        printf(" data=");
        for (size_t i = 0; i < n; i++) printf("%02x", b[i]);
    }
    printf("\n");
    fflush(stdout);
}

int main(int argc, char **argv) {
    if (argc < 2) { fprintf(stderr, "usage: see header\n"); return 2; }
    if (sls_init()) return 1;

    if (!strcmp(argv[1], "spaces")) {
        uint64_t alt = sls_dump_spaces();
        printf("ALT_SPACE %llu\n", alt);
        return 0;
    }
    if (!strcmp(argv[1], "reads") && argc >= 3) {
        return sls_bench_reads((uint32_t)strtoul(argv[2], NULL, 10));
    }
    if (!strcmp(argv[1], "batch") && argc >= 4) {
        int iters = atoi(argv[2]);
        uint32_t wids[64];
        int n = 0;
        for (int i = 3; i < argc && n < 64; i++)
            wids[n++] = (uint32_t)strtoul(argv[i], NULL, 10);
        return sls_bench_batch(wids, n, iters);
    }
    if (!strcmp(argv[1], "matrix") && argc >= 3) {
        uint32_t wid = (uint32_t)strtoul(argv[2], NULL, 10);
        uint64_t alt = argc >= 4 ? strtoull(argv[3], NULL, 10) : 0;
        int lvl = argc >= 5 ? atoi(argv[4]) : -1;
        return sls_run_matrix(wid, alt, lvl);
    }
    if (!strcmp(argv[1], "pmove") && argc >= 5) {
        uint32_t wid = (uint32_t)strtoul(argv[2], NULL, 10);
        CGPoint p = CGPointMake(atof(argv[3]), atof(argv[4]));
        uint64_t hold_ms = argc >= 6 ? strtoull(argv[5], NULL, 10) : 0;
        int use_txn = (argc >= 7 && !strcmp(argv[6], "txn"));
        CGErr r;
        if (use_txn) {
            CFTypeRef t = pSLSTransactionCreate(g_cid);
            pSLSTransactionMoveWindowWithGroup(t, wid, p);
            pSLSTransactionCommit(t, 0);
            CFRelease(t);
            r = 0;
        } else {
            r = pSLSMoveWindow(g_cid, wid, &p);
        }
        CGRect b = CGRectNull;
        pSLSGetWindowBounds(g_cid, wid, &b);
        printf("PMOVE wid=%u -> (%.0f,%.0f) %s ret=%d selfreadback=(%.0f,%.0f %.0fx%.0f) t=%llu holding=%llums\n",
               wid, p.x, p.y, use_txn ? "txn" : "direct", r, b.origin.x,
               b.origin.y, b.size.width, b.size.height, now_ns(), hold_ms);
        fflush(stdout);
        if (hold_ms) usleep((useconds_t)(hold_ms * 1000));
        printf("PMOVE exiting (connection closing) t=%llu\n", now_ns());
        return 0;
    }
    // Independent, cross-process authoritative read via CGWindowList.
    if (!strcmp(argv[1], "info") && argc >= 3) {
        uint32_t wid = (uint32_t)strtoul(argv[2], NULL, 10);
        CFArrayRef arr = CGWindowListCopyWindowInfo(
            kCGWindowListOptionIncludingWindow | kCGWindowListOptionAll, wid);
        if (!arr || CFArrayGetCount(arr) == 0) {
            printf("INFO wid=%u NOT_FOUND t=%llu\n", wid, now_ns());
            return 1;
        }
        CFDictionaryRef w = CFArrayGetValueAtIndex(arr, 0);
        double alpha = -1, layer = -1;
        CFNumberRef a = CFDictionaryGetValue(w, kCGWindowAlpha);
        CFNumberRef l = CFDictionaryGetValue(w, kCGWindowLayer);
        if (a) CFNumberGetValue(a, kCFNumberDoubleType, &alpha);
        if (l) CFNumberGetValue(l, kCFNumberDoubleType, &layer);
        CGRect b = CGRectNull;
        CFDictionaryRef bd = CFDictionaryGetValue(w, kCGWindowBounds);
        if (bd) CGRectMakeWithDictionaryRepresentation(bd, &b);
        printf("INFO wid=%u alpha=%.3f layer=%.0f bounds=(%.0f,%.0f %.0fx%.0f) t=%llu\n",
               wid, alpha, layer, b.origin.x, b.origin.y, b.size.width,
               b.size.height, now_ns());
        CFRelease(arr);
        return 0;
    }
    // Apply a render-property mutation, HOLD (external reader observes), restore.
    if (!strcmp(argv[1], "phold") && argc >= 5) {
        uint32_t wid = (uint32_t)strtoul(argv[2], NULL, 10);
        const char *what = argv[3];
        double v = atof(argv[4]);
        uint64_t hold_ms = argc >= 6 ? strtoull(argv[5], NULL, 10) : 2000;
        int r = -999;
        if (!strcmp(what, "alpha")) r = pSLSSetWindowAlpha(g_cid, wid, (float)v);
        else if (!strcmp(what, "level")) r = pSLSSetWindowLevel(g_cid, wid, (int)v);
        else if (!strcmp(what, "orderout")) r = pSLSOrderWindow(g_cid, wid, 0, 0);
        printf("PHOLD wid=%u %s=%g ret=%d holding=%llums t=%llu\n", wid, what, v,
               r, hold_ms, now_ns());
        fflush(stdout);
        usleep((useconds_t)(hold_ms * 1000));
        // restore
        if (!strcmp(what, "alpha")) pSLSSetWindowAlpha(g_cid, wid, 1.0f);
        else if (!strcmp(what, "level")) pSLSSetWindowLevel(g_cid, wid, 0);
        else if (!strcmp(what, "orderout")) pSLSOrderWindow(g_cid, wid, 1, 0);
        printf("PHOLD restored, exiting t=%llu\n", now_ns());
        return 0;
    }
    if (!strcmp(argv[1], "notify") && argc >= 3) {
        uint32_t wids[16];
        int n = 0;
        for (int i = 2; i < argc && n < 16; i++)
            wids[n++] = (uint32_t)strtoul(argv[i], NULL, 10);
        uint32_t events[] = {806, 807, 808, 815, 816, 1325, 1326};
        for (size_t i = 0; i < sizeof events / sizeof *events; i++) {
            CGErr r = pSLSRegisterConnectionNotifyProc(g_cid, notify_cb,
                                                       events[i], NULL);
            printf("REG type=%u ret=%d\n", events[i], r);
        }
        CGErr r = pSLSRequestNotificationsForWindows(g_cid, wids, n);
        printf("REQ windows n=%d ret=%d t=%llu\n", n, r, now_ns());
        fflush(stdout);
        CFRunLoopRun();
        return 0;
    }
    if (!strcmp(argv[1], "watch") && argc >= 4) {
        uint64_t dur_ms = strtoull(argv[2], NULL, 10);
        uint32_t wids[16];
        CGRect last[16];
        int n = 0;
        for (int i = 3; i < argc && n < 16; i++) {
            wids[n] = (uint32_t)strtoul(argv[i], NULL, 10);
            last[n] = CGRectNull;
            n++;
        }
        uint64_t end = now_ns() + dur_ms * 1000000ull;
        printf("WATCH start t=%llu\n", now_ns());
        fflush(stdout);
        while (now_ns() < end) {
            for (int i = 0; i < n; i++) {
                CGRect r = CGRectNull;
                CGErr e = pSLSGetWindowBounds(g_cid, wids[i], &r);
                if (e != 0) r = CGRectMake(-1, -1, -1, -1);
                if (!CGRectEqualToRect(r, last[i])) {
                    printf("CHG t=%llu wid=%u %.1f,%.1f %.1fx%.1f\n", now_ns(),
                           wids[i], r.origin.x, r.origin.y, r.size.width,
                           r.size.height);
                    last[i] = r;
                }
            }
            usleep(500);
        }
        printf("WATCH end t=%llu\n", now_ns());
        fflush(stdout);
        return 0;
    }
    fprintf(stderr, "bad args\n");
    return 2;
}
