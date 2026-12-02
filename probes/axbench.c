// axbench — Accessibility write/read latency against one window.
//
//   axbench <pid> <wid> <iters> [timeout_s]   latency stats, restores frame
//   axbench hold <pid> <wid> <x> <y> <ms>     AX-move and hold (for an
//                                             independent watcher to confirm)
//   axbench hung <pid> <wid> <timeout_s>      one set on a (SIGSTOP'd) app:
//                                             how long until it gives up?

#include <ApplicationServices/ApplicationServices.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>

extern AXError _AXUIElementGetWindow(AXUIElementRef, CGWindowID *);

static uint64_t now_ns(void) { return clock_gettime_nsec_np(CLOCK_UPTIME_RAW); }

static AXUIElementRef find_window(AXUIElementRef app, CGWindowID wid) {
    CFArrayRef wins = NULL;
    AXError e = AXUIElementCopyAttributeValue(app, kAXWindowsAttribute, (CFTypeRef *)&wins);
    if (e != kAXErrorSuccess || !wins) { fprintf(stderr, "AXWindows err=%d\n", e); return NULL; }
    AXUIElementRef hit = NULL;
    for (CFIndex i = 0; i < CFArrayGetCount(wins); i++) {
        AXUIElementRef w = (AXUIElementRef)CFArrayGetValueAtIndex(wins, i);
        CGWindowID id = 0;
        if (_AXUIElementGetWindow(w, &id) == kAXErrorSuccess && id == wid) {
            hit = (AXUIElementRef)CFRetain(w);
            break;
        }
    }
    fprintf(stderr, "AXWindows count=%ld match=%s\n", (long)CFArrayGetCount(wins), hit ? "yes" : "no");
    CFRelease(wins);
    return hit;
}

static AXError set_pos(AXUIElementRef w, CGPoint p) {
    AXValueRef v = AXValueCreate(kAXValueCGPointType, &p);
    AXError e = AXUIElementSetAttributeValue(w, kAXPositionAttribute, v);
    CFRelease(v);
    return e;
}
static AXError set_size(AXUIElementRef w, CGSize s) {
    AXValueRef v = AXValueCreate(kAXValueCGSizeType, &s);
    AXError e = AXUIElementSetAttributeValue(w, kAXSizeAttribute, v);
    CFRelease(v);
    return e;
}
static AXError get_pos(AXUIElementRef w, CGPoint *p) {
    AXValueRef v = NULL;
    AXError e = AXUIElementCopyAttributeValue(w, kAXPositionAttribute, (CFTypeRef *)&v);
    if (e == kAXErrorSuccess) { AXValueGetValue(v, kAXValueCGPointType, p); CFRelease(v); }
    return e;
}
static AXError get_size(AXUIElementRef w, CGSize *s) {
    AXValueRef v = NULL;
    AXError e = AXUIElementCopyAttributeValue(w, kAXSizeAttribute, (CFTypeRef *)&v);
    if (e == kAXErrorSuccess) { AXValueGetValue(v, kAXValueCGSizeType, s); CFRelease(v); }
    return e;
}

static int cmp_u64(const void *a, const void *b) {
    uint64_t x = *(const uint64_t *)a, y = *(const uint64_t *)b;
    return x < y ? -1 : x > y;
}
static void report(const char *name, uint64_t *s, int n, int errs) {
    qsort(s, n, sizeof *s, cmp_u64);
    printf("AX %-22s n=%d med=%6.1fus p95=%7.1fus max=%8.1fus errs=%d\n", name, n,
           s[n / 2] / 1e3, s[(int)(n * 0.95)] / 1e3, s[n - 1] / 1e3, errs);
}

int main(int argc, char **argv) {
    if (argc >= 6 && !strcmp(argv[1], "size")) {   // size-only set, then read back
        pid_t pid = atoi(argv[2]);
        AXUIElementRef app = AXUIElementCreateApplication(pid);
        AXUIElementRef w = find_window(app, (CGWindowID)strtoul(argv[3], NULL, 10));
        if (!w) return 1;
        set_size(w, CGSizeMake(atof(argv[4]), atof(argv[5])));
        usleep(200000);
        CGPoint p; CGSize z; get_pos(w, &p); get_size(w, &z);
        printf("SIZE asked %sx%s -> now (%.0f,%.0f %.0fx%.0f) right=%.0f bottom=%.0f\n", argv[4], argv[5], p.x, p.y, z.width, z.height, p.x + z.width, p.y + z.height);
        return 0;
    }
    if (argc >= 8 && !strcmp(argv[1], "set")) {
        pid_t pid = atoi(argv[2]);
        AXUIElementRef app = AXUIElementCreateApplication(pid);
        AXUIElementSetMessagingTimeout(app, 1.0);
        AXUIElementRef w = find_window(app, (CGWindowID)strtoul(argv[3], NULL, 10));
        if (!w) return 1;
        CGPoint p = CGPointMake(atof(argv[4]), atof(argv[5]));
        CGSize z = CGSizeMake(atof(argv[6]), atof(argv[7]));
        for (int attempt = 1; attempt <= 5; attempt++) {
            set_pos(w, p); set_size(w, z);
            usleep(150000);
            CGPoint gp; CGSize gs; get_pos(w, &gp); get_size(w, &gs);
            printf("SET attempt=%d now=(%.0f,%.0f %.0fx%.0f)\n", attempt, gp.x, gp.y, gs.width, gs.height);
            if (gp.x == p.x && gp.y == p.y && gs.width == z.width && gs.height == z.height) return 0;
        }
        return 1;
    }
    if (argc >= 7 && !strcmp(argv[1], "hold")) {
        pid_t pid = atoi(argv[2]);
        AXUIElementRef app = AXUIElementCreateApplication(pid);
        AXUIElementRef w = find_window(app, (CGWindowID)strtoul(argv[3], NULL, 10));
        if (!w) return 1;
        CGPoint orig; get_pos(w, &orig);
        uint64_t t0 = now_ns();
        AXError e = set_pos(w, CGPointMake(atof(argv[4]), atof(argv[5])));
        printf("HOLD set_pos err=%d took=%.1fus orig=(%.0f,%.0f)\n", e, (now_ns() - t0) / 1e3, orig.x, orig.y);
        fflush(stdout);
        usleep((useconds_t)atoi(argv[6]) * 1000);
        set_pos(w, orig);
        printf("HOLD restored\n");
        return 0;
    }
    if (argc >= 5 && !strcmp(argv[1], "hung")) {
        pid_t pid = atoi(argv[2]);
        AXUIElementRef app = AXUIElementCreateApplication(pid);
        AXUIElementRef w = find_window(app, (CGWindowID)strtoul(argv[3], NULL, 10));
        if (!w) return 1;
        float to = atof(argv[4]);
        if (to > 0) AXUIElementSetMessagingTimeout(w, to);
        printf("HUNG ready (timeout=%.2fs) — stop the app now\n", to);
        fflush(stdout);
        sleep(1); // caller SIGSTOPs the app during this window
        uint64_t t0 = now_ns();
        AXError e = set_pos(w, CGPointMake(300, 300));
        printf("HUNG set_pos err=%d took=%.3fs\n", e, (now_ns() - t0) / 1e9);
        return 0;
    }
    if (argc < 4) { fprintf(stderr, "usage: see header\n"); return 2; }

    pid_t pid = atoi(argv[1]);
    CGWindowID wid = (CGWindowID)strtoul(argv[2], NULL, 10);
    int iters = atoi(argv[3]);
    if (iters > 2000) iters = 2000;
    float to = argc >= 5 ? atof(argv[4]) : 0;

    AXUIElementRef app = AXUIElementCreateApplication(pid);
    if (to > 0) AXUIElementSetMessagingTimeout(app, to);
    uint64_t t0 = now_ns();
    AXUIElementRef w = find_window(app, wid);
    printf("AX find_window (enumerate+match) %.1fus\n", (now_ns() - t0) / 1e3);
    if (!w) return 1;
    if (to > 0) AXUIElementSetMessagingTimeout(w, to);

    CGPoint op; CGSize os;
    if (get_pos(w, &op) || get_size(w, &os)) { fprintf(stderr, "cannot read frame\n"); return 1; }
    printf("AX original frame (%.0f,%.0f %.0fx%.0f)\n", op.x, op.y, os.width, os.height);

    static uint64_t s[2000];
    int errs;

    errs = 0;
    for (int i = 0; i < iters; i++) {
        CGPoint p = CGPointMake(op.x + ((i & 1) ? 8 : -8), op.y);
        uint64_t a = now_ns(); if (set_pos(w, p)) errs++; s[i] = now_ns() - a;
    }
    report("set_position", s, iters, errs);

    errs = 0;
    for (int i = 0; i < iters; i++) {
        CGSize z = CGSizeMake(os.width + ((i & 1) ? 10 : -10), os.height);
        uint64_t a = now_ns(); if (set_size(w, z)) errs++; s[i] = now_ns() - a;
    }
    report("set_size", s, iters, errs);

    errs = 0;
    for (int i = 0; i < iters; i++) {
        CGPoint p; uint64_t a = now_ns(); if (get_pos(w, &p)) errs++; s[i] = now_ns() - a;
    }
    report("get_position", s, iters, errs);

    // AeroSpace-style full frame: size, position, size (3 round-trips)
    errs = 0;
    for (int i = 0; i < iters; i++) {
        int d = (i & 1) ? 8 : -8;
        uint64_t a = now_ns();
        errs += set_size(w, CGSizeMake(os.width + d, os.height)) != 0;
        errs += set_pos(w, CGPointMake(op.x + d, op.y)) != 0;
        errs += set_size(w, CGSizeMake(os.width + d, os.height)) != 0;
        s[i] = now_ns() - a;
    }
    report("frame size+pos+size", s, iters, errs);

    // Minimal full frame: position, size (2 round-trips)
    errs = 0;
    for (int i = 0; i < iters; i++) {
        int d = (i & 1) ? 8 : -8;
        uint64_t a = now_ns();
        errs += set_pos(w, CGPointMake(op.x + d, op.y)) != 0;
        errs += set_size(w, CGSizeMake(os.width + d, os.height)) != 0;
        s[i] = now_ns() - a;
    }
    report("frame pos+size", s, iters, errs);

    set_size(w, os);
    set_pos(w, op);
    CGPoint fp; CGSize fs; get_pos(w, &fp); get_size(w, &fs);
    printf("AX restored frame (%.0f,%.0f %.0fx%.0f)\n", fp.x, fp.y, fs.width, fs.height);
    return 0;
}
