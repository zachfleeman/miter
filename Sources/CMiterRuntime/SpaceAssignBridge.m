#import <Foundation/Foundation.h>
#include <CoreFoundation/CoreFoundation.h>
#include <dlfcn.h>
#include <mach/mach.h>
#include <mach/mach_time.h>
#include <objc/message.h>
#include <os/lock.h>
#include <stdatomic.h>
#include <stdint.h>
#include <unistd.h>

#import "CMiterRuntime.h"

// Objective-C bridge to `WindowManager.app`'s `com.apple.windowmanager.server` service
// (`handleXPCWindowTransaction:` via FrontBoard `BSServiceConnection`), used only to assign
// window Space membership through WindowManager.app's own transaction handler on macOS builds
// where bridged `SLSBridgedSpace*` operations are disabled. All ObjC calls are guarded by
// `@try/@catch` and selector checks so an OS mismatch degrades to an error code, never a crash.

@interface MiterSpaceCBTarget : NSObject
@end
@implementation MiterSpaceCBTarget
- (void)makeKeyWindowWithWindowIdentifier:(id)a {}
- (void)resignKeyWindowWithWindowIdentifier:(id)a {}
- (void)updateStages:(id)a displayChangeSeed:(unsigned long long)s {}
- (void)windowMiniaturizationResponse:(id)a {}
- (void)windowDeminiaturizationResponse:(id)a {}
- (void)hideApplicationResponse:(id)a {}
- (void)unhideApplicationResponse:(id)a {}
- (void)proposeKeyAndMainApplicationResponse:(id)a mainWindow:(id)b {}
- (void)applyAgentPropertySnapshots:(id)a {}
- (void)performResizeWindowRequest:(id)a {}
- (void)handleRestoreTilingStateActionResponse:(id)a {}
- (void)performFullscreenTileRequest:(id)a reply:(id)b {}
- (void)performFullscreenExitRequest:(id)a reply:(id)b {}
- (void)refreshTilingConstraintsWithWindowIdentifier:(id)a reply:(id)b {}
- (void)holdTearOffTabDragWithWindowIdentifier:(id)a {}
- (void)releaseTearOffTabDragWithWindowIdentifier:(id)a {}
@end

static dispatch_queue_t gSBBridgeQ = nil;
static dispatch_queue_t gSBCBQueue = nil;
static _Atomic(miter_wg_t) gSBWorkgroup = NULL;
static _Thread_local bool gSBOnBridgeThread = false;

static Class gWmxpcCls = Nil, gBSConnCls = Nil, gSnapCls = Nil, gTxCls = Nil, gActCls = Nil, gInfoCls = Nil;
static id gBSConn = nil;
static id gBSProxy = nil;
static MiterSpaceCBTarget *gCBTarget = nil;
static NSMutableSet<NSNumber *> *gRegisteredWids = nil;
static os_unfair_lock gSBStateLock = OS_UNFAIR_LOCK_INIT;
static _Atomic bool gSBInvalidated = false;
static _Atomic uint64_t gSBConnGen = 0;

void miter_space_bridge_set_workgroup(miter_wg_t wg) {
    atomic_store_explicit(&gSBWorkgroup, wg, memory_order_release);
}

// Typed init-family declarations so ARC emits ObjCMessageExpr (+1 init convention) instead of
// casted objc_msgSend C calls, which mis-balance ARC's temporary `alloc` release when `init` replaces/returns nil.
@interface NSObject (MiterSpaceBridgeInits)
- (id)initWithWindowIdentifier:(id)windowIdentifier;
- (id)initLifecycleActionWithType:(int64_t)type properties:(id)properties fences:(id)fences;
- (id)initWithWindowID:(id)windowID spaces:(id)spaces removingFromSpacesMatching:(unsigned int)mask;
- (id)initWithAssignToSpacesActionInfo:(id)info fences:(id)fences;
@end

static void sb_safe_invalidate(id conn) {
    if (!conn) return;
    @try { [(id)conn invalidate]; } @catch (__unused NSException *e) {}
}

static void sb_mark_invalidated_for_gen(uint64_t gen) {
    os_unfair_lock_lock(&gSBStateLock);
    if (gen == atomic_load_explicit(&gSBConnGen, memory_order_acquire)) {
        atomic_store(&gSBInvalidated, true);
    }
    os_unfair_lock_unlock(&gSBStateLock);
}

static void sb_invalidate_current_connection(void) {
    os_unfair_lock_lock(&gSBStateLock);
    atomic_store(&gSBInvalidated, true);
    os_unfair_lock_unlock(&gSBStateLock);
}

typedef int (*SLSMainConnFn)(void);
typedef int (*SLSNewConnFn)(int, int *);
typedef CFArrayRef (*SLSCopySpacesForWindowsFn)(int, int, CFArrayRef);
static SLSMainConnFn pSLSMainConn = NULL;
static SLSCopySpacesForWindowsFn pSLSCopySpaces = NULL;
static int gSBCid = 0;
static mach_timebase_info_data_t gSBTimebase = {0, 0};

static void sb_init_queues_once(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        mach_timebase_info(&gSBTimebase);
        miter_wg_t wg = atomic_load_explicit(&gSBWorkgroup, memory_order_acquire);
        if (wg) {
            // Distinct P-core workloops so gSBBridgeQ semaphore waits never deadlock gSBCBQueue callbacks.
            gSBBridgeQ = miter_wg_make_workloop("miter.space-bridge", wg);
            gSBCBQueue = miter_wg_make_workloop("miter.space-bridge.cb", wg);
        }
        if (!gSBBridgeQ) {
            dispatch_queue_attr_t attr = dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INTERACTIVE, 0);
            gSBBridgeQ = dispatch_queue_create("miter.space-bridge", attr);
        }
        if (!gSBCBQueue) {
            dispatch_queue_attr_t attr = dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INTERACTIVE, 0);
            gSBCBQueue = dispatch_queue_create("miter.space-bridge.cb", attr);
        }
        void *sl = dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight", RTLD_NOW);
        pSLSMainConn = (SLSMainConnFn)dlsym(sl, "SLSMainConnectionID");
        pSLSCopySpaces = (SLSCopySpacesForWindowsFn)dlsym(sl, "SLSCopySpacesForWindows");
        SLSNewConnFn pSLSNewConn = (SLSNewConnFn)dlsym(sl, "SLSNewConnection");
        if (pSLSNewConn) {
            int c = 0;
            if (pSLSNewConn(0, &c) == 0 && c != 0) gSBCid = c;
        }
    });
}

static int sb_read_cid(void) {
    sb_init_queues_once();
    return gSBCid != 0 ? gSBCid : (pSLSMainConn ? pSLSMainConn() : 0);
}

static void sb_sleep_us(uint64_t usec) {
    if (gSBTimebase.numer == 0 || gSBTimebase.denom == 0) {
        usleep((useconds_t)usec);
        return;
    }
    uint64_t ticks = (uint64_t)((__uint128_t)(usec * 1000ULL) * gSBTimebase.denom / gSBTimebase.numer);
    mach_wait_until(mach_absolute_time() + ticks);
}

static void sb_run_on_bridge_sync(void (^work)(void)) {
    sb_init_queues_once();
    if (gSBOnBridgeThread) {
        work();
    } else {
        dispatch_async_and_wait(gSBBridgeQ, ^{
            gSBOnBridgeThread = true;
            work();
            gSBOnBridgeThread = false;
        });
    }
}

static bool sb_classes_present(void) {
    // Immutable once cached: classes never disappear at runtime, and this must never hop to
    // gSBBridgeQ (main-actor callers read `available` on hot paths).
    static dispatch_once_t once;
    static BOOL ok = NO;
    dispatch_once(&once, ^{
        dlopen("/System/Library/PrivateFrameworks/WindowManagement.framework/WindowManagement", RTLD_NOW);
        dlopen("/System/Library/PrivateFrameworks/FrontBoard.framework/FrontBoard", RTLD_NOW);
        gWmxpcCls = NSClassFromString(@"WMXPCInterface");
        gBSConnCls = NSClassFromString(@"BSServiceConnection");
        gSnapCls = NSClassFromString(@"WMWindowPropertySnapshot");
        gTxCls = NSClassFromString(@"WMXPCWindowTransaction");
        gActCls = NSClassFromString(@"WMXPCWindowTransactionAction");
        gInfoCls = NSClassFromString(@"_WMAssignToSpacesActionInfo");
        ok = gWmxpcCls && gBSConnCls && gSnapCls && gTxCls && gActCls && gInfoCls
            && [gWmxpcCls respondsToSelector:@selector(appServiceEndpoint)]
            && [gWmxpcCls respondsToSelector:@selector(serviceInterface)]
            && [gBSConnCls respondsToSelector:@selector(connectionWithEndpoint:)];
    });
    return ok;
}

bool miter_space_bridge_available(void) {
    @try { return sb_classes_present(); } @catch (__unused NSException *e) { return false; }
}

@interface SBSemBox : NSObject
@property(nonatomic) dispatch_semaphore_t sem;
@property(nonatomic) BOOL done;
@property(nonatomic) BOOL hasErr;
@end
@implementation SBSemBox
@end

static int sb_send_actions(NSArray *acts) {
    os_unfair_lock_lock(&gSBStateLock);
    id proxy = gBSProxy;
    os_unfair_lock_unlock(&gSBStateLock);
    if (!proxy) return -3;
    id txn = [(id)[gTxCls alloc] init];
    ((void (*)(id, SEL, id))objc_msgSend)(txn, @selector(setActions:), acts);
    SBSemBox *box = [SBSemBox new];
    box.sem = dispatch_semaphore_create(0);
    void (^cb)(id) = ^(id arg) {
        box.hasErr = (arg != nil);
        box.done = YES;
        dispatch_semaphore_signal(box.sem);
    };
    @try {
        ((void (*)(id, SEL, id, id))objc_msgSend)(proxy, @selector(handleXPCWindowTransaction:completionHandler:), txn, cb);
    } @catch (__unused NSException *e) {
        return -3;
    }
    // Successful semaphore wait synchronizes-with callback writes; on timeout never touch box flags.
    if (dispatch_semaphore_wait(box.sem, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.25 * NSEC_PER_SEC))) != 0) return -4;
    return box.hasErr ? -5 : 0;
}

static id sb_build_life_action(uint32_t wid) {
    NSString *key = [NSString stringWithFormat:@"miter.space.wid.%u", wid];
    id snap = [(id)[gSnapCls alloc] initWithWindowIdentifier:key];
    ((void (*)(id, SEL, uint32_t))objc_msgSend)(snap, @selector(setCGWindowID:), wid);
    ((void (*)(id, SEL, uint64_t))objc_msgSend)(snap, @selector(setValidProperties:), (uint64_t)0x40);
    return [(id)[gActCls alloc] initLifecycleActionWithType:(int64_t)2 properties:snap fences:nil];
}

static id sb_build_assign_action(uint32_t wid, uint64_t targetSid, uint32_t mask) {
    NSString *key = [NSString stringWithFormat:@"miter.space.wid.%u", wid];
    NSMutableSet<NSNumber *> *ss = [NSMutableSet set];
    if (targetSid != 0) [ss addObject:[NSNumber numberWithUnsignedLongLong:targetSid]];
    id info = [(id)[gInfoCls alloc] initWithWindowID:key spaces:ss removingFromSpacesMatching:(unsigned int)mask];
    return [(id)[gActCls alloc] initWithAssignToSpacesActionInfo:info fences:nil];
}

static int sb_setup_locked(void) {
    os_unfair_lock_lock(&gSBStateLock);
    BOOL alive = (gBSProxy != nil && !atomic_load(&gSBInvalidated));
    os_unfair_lock_unlock(&gSBStateLock);
    if (alive) return 0;

    @try {
        if (!sb_classes_present()) return -2;
        id ep = ((id (*)(Class, SEL))objc_msgSend)(gWmxpcCls, @selector(appServiceEndpoint));
        id iface = ((id (*)(Class, SEL))objc_msgSend)(gWmxpcCls, @selector(serviceInterface));
        if (!ep || !iface) return -2;

        // Bump generation and install clean flags BEFORE activate so old handlers can never poison
        // the new connection and handlers firing during activate are not clobbered afterwards.
        os_unfair_lock_lock(&gSBStateLock);
        id oldConn = gBSConn;
        gBSConn = nil; gBSProxy = nil;
        uint64_t myGen = atomic_load_explicit(&gSBConnGen, memory_order_relaxed) + 1;
        atomic_store_explicit(&gSBConnGen, myGen, memory_order_release);
        atomic_store(&gSBInvalidated, false);
        gRegisteredWids = [NSMutableSet set];
        os_unfair_lock_unlock(&gSBStateLock);
        sb_safe_invalidate(oldConn);   // outside gSBStateLock

        MiterSpaceCBTarget *target = [MiterSpaceCBTarget new];
        id conn = nil;
        @try {
            conn = ((id (*)(Class, SEL, id))objc_msgSend)(gBSConnCls, @selector(connectionWithEndpoint:), ep);
            if (!conn) return -2;
            dispatch_queue_t cbq = gSBCBQueue;
            uint64_t gen = myGen;
            ((void (*)(id, SEL, id))objc_msgSend)(conn, @selector(configureConnection:), ^(id cfg){
                ((void (*)(id, SEL, id))objc_msgSend)(cfg, @selector(setInterface:), iface);
                ((void (*)(id, SEL, id))objc_msgSend)(cfg, @selector(setInterfaceTarget:), target);
                ((void (*)(id, SEL, id))objc_msgSend)(cfg, @selector(setTargetQueue:), cbq);
                ((void (*)(id, SEL, id))objc_msgSend)(cfg, @selector(setInvalidationHandler:), ^{ sb_mark_invalidated_for_gen(gen); });
                ((void (*)(id, SEL, id))objc_msgSend)(cfg, @selector(setInterruptionHandler:), ^{ sb_mark_invalidated_for_gen(gen); });
            });
            ((void (*)(id, SEL))objc_msgSend)(conn, @selector(activate));
            id proxy = ((id (*)(id, SEL))objc_msgSend)(conn, @selector(remoteTarget));
            if (!proxy) { sb_safe_invalidate(conn); return -2; }

            os_unfair_lock_lock(&gSBStateLock);
            if (gen != atomic_load_explicit(&gSBConnGen, memory_order_acquire) || atomic_load(&gSBInvalidated)) {
                os_unfair_lock_unlock(&gSBStateLock);
                sb_safe_invalidate(conn);
                return -2;
            }
            gCBTarget = target;
            gBSConn = conn;
            gBSProxy = proxy;
            gRegisteredWids = [NSMutableSet set];
            os_unfair_lock_unlock(&gSBStateLock);
            return 0;
        } @catch (__unused NSException *e) {
            // Never let an activated BSServiceConnection dealloc without invalidate (BRK #0 in dealloc).
            sb_safe_invalidate(conn);
            return -2;
        }
    } @catch (__unused NSException *e) {
        return -2;
    }
}

int miter_space_bridge_setup(void) {
    __block int rc = -1;
    sb_run_on_bridge_sync(^{ rc = sb_setup_locked(); });
    return rc;
}

static bool sb_space_list_contains(int cid, CFArrayRef warr, CFTypeRef sidNum) {
    if (!pSLSCopySpaces || cid == 0 || !warr) return false;
    CFArrayRef sps = pSLSCopySpaces(cid, 0xf, warr);
    if (!sps) return false;
    bool found = CFArrayContainsValue(sps, CFRangeMake(0, CFArrayGetCount(sps)), sidNum);
    CFRelease(sps);
    return found;
}

int miter_space_assign_batch(const miter_space_op_t *ops, uint32_t count, uint32_t confirmTimeoutMs) {
    if (!ops || count == 0 || count > 512) return -20;
    __block int result = -1;
    sb_run_on_bridge_sync(^{
        @try {
            int rc = sb_setup_locked();
            if (rc != 0) { result = rc; return; }

            // Register keys once per connection generation for windows not yet registered.
            NSMutableArray *lifeActs = [NSMutableArray array];
            NSMutableArray *pendingWidNums = [NSMutableArray array];
            NSMutableSet<NSNumber *> *seenLocal = [NSMutableSet set];
            for (uint32_t i = 0; i < count; i++) {
                uint32_t wid = ops[i].wid;
                if (wid == 0) continue;
                NSNumber *wn = [NSNumber numberWithUnsignedInt:wid];
                if ([seenLocal containsObject:wn]) continue;
                [seenLocal addObject:wn];
                os_unfair_lock_lock(&gSBStateLock);
                BOOL seen = [gRegisteredWids containsObject:wn];
                os_unfair_lock_unlock(&gSBStateLock);
                if (!seen) {
                    [lifeActs addObject:sb_build_life_action(wid)];
                    [pendingWidNums addObject:wn];
                }
            }
            if (lifeActs.count > 0) {
                int lrc = sb_send_actions(lifeActs);
                if (lrc != 0) {
                    if (lrc == -3) sb_invalidate_current_connection();
                    // Distinct codes (-13/-14/-15) tell callers NO assign was ever sent (safe to roll back & retry).
                    result = lrc - 10;
                    return;
                }
                os_unfair_lock_lock(&gSBStateLock);
                if (gRegisteredWids) [gRegisteredWids addObjectsFromArray:pendingWidNums];
                os_unfair_lock_unlock(&gSBStateLock);
            }

            NSMutableArray *assignActs = [NSMutableArray array];
            for (uint32_t i = 0; i < count; i++) {
                uint32_t wid = ops[i].wid;
                if (wid == 0) continue;
                [assignActs addObject:sb_build_assign_action(wid, ops[i].targetSid, ops[i].mask)];
            }
            if (assignActs.count == 0) { result = 0; return; }
            rc = sb_send_actions(assignActs);
            if (rc != 0) {
                if (rc == -3) sb_invalidate_current_connection();
                result = rc;
                return;
            }

            if (confirmTimeoutMs == 0 || !pSLSCopySpaces) { result = 0; return; }
            uint32_t checkCount = 0;
            for (uint32_t i = 0; i < count; i++) {
                if (ops[i].wid != 0 && ops[i].targetSid != 0) checkCount++;
            }
            if (checkCount == 0) { result = 0; return; }
            int cid = sb_read_cid();
            if (cid == 0) { result = 1; return; }

            uint64_t deadline = clock_gettime_nsec_np(CLOCK_UPTIME_RAW) + (uint64_t)confirmTimeoutMs * 1000000ULL;
            CFArrayRef stackWarrs[16] = {0};
            CFTypeRef stackSids[16] = {0};
            bool stackDone[16] = {0};
            bool useHeap = count > 16;
            CFArrayRef *warrs = useHeap ? (CFArrayRef *)calloc(count, sizeof(CFArrayRef)) : stackWarrs;
            CFTypeRef *sids = useHeap ? (CFTypeRef *)calloc(count, sizeof(CFTypeRef)) : stackSids;
            bool *done = useHeap ? (bool *)calloc(count, sizeof(bool)) : stackDone;
            int resCode = -7;   // post-send confirmation failure (alloc or exception after assign acked)
            // Inner catch ensures post-send exceptions return -7 (never rolled back) while outer -6
            // stays strictly pre-send. @finally frees buffers on both paths.
            @try {
                if (warrs && sids && done) {
                    for (uint32_t i = 0; i < count; i++) {
                        if (ops[i].wid == 0 || ops[i].targetSid == 0) { done[i] = true; continue; }
                        int32_t w = (int32_t)ops[i].wid;
                        int64_t ts = (int64_t)ops[i].targetSid;
                        CFNumberRef wn = CFNumberCreate(kCFAllocatorDefault, kCFNumberSInt32Type, &w);
                        if (wn) {
                            warrs[i] = CFArrayCreate(kCFAllocatorDefault, (const void *[]){wn}, 1, &kCFTypeArrayCallBacks);
                            CFRelease(wn);
                        }
                        sids[i] = (CFTypeRef)CFNumberCreate(kCFAllocatorDefault, kCFNumberSInt64Type, &ts);
                    }
                    resCode = 1;
                    for (;;) {
                        BOOL allIn = YES;
                        for (uint32_t i = 0; i < count; i++) {
                            if (done[i]) continue;
                            if (warrs[i] && sids[i] && sb_space_list_contains(cid, warrs[i], sids[i])) {
                                done[i] = true;
                            } else {
                                allIn = NO;
                            }
                        }
                        if (allIn) { resCode = 0; break; }
                        if (clock_gettime_nsec_np(CLOCK_UPTIME_RAW) >= deadline) { resCode = 1; break; }
                        sb_sleep_us(250);
                    }
                }
            } @catch (__unused NSException *e) {
                resCode = -7;
            } @finally {
                if (warrs) {
                    for (uint32_t i = 0; i < count; i++) if (warrs[i]) CFRelease(warrs[i]);
                    if (useHeap) free(warrs);
                }
                if (sids) {
                    for (uint32_t i = 0; i < count; i++) if (sids[i]) CFRelease(sids[i]);
                    if (useHeap) free(sids);
                }
                if (done && useHeap) free(done);
            }
            result = resCode;
            return;
        } @catch (__unused NSException *e) {
            result = -6;
        }
    });
    return result;
}

int miter_space_assign(const uint32_t *wids, uint32_t count, uint64_t targetSid,
                       uint32_t mask, uint32_t confirmTimeoutMs) {
    if (!wids || count == 0 || count > 512) return -20;
    miter_space_op_t stackOps[32];
    miter_space_op_t *ops = count <= 32 ? stackOps : (miter_space_op_t *)malloc(count * sizeof(miter_space_op_t));
    if (!ops) return -20;
    for (uint32_t i = 0; i < count; i++) {
        ops[i].wid = wids[i];
        ops[i].targetSid = targetSid;
        ops[i].mask = mask;
    }
    int rc = miter_space_assign_batch(ops, count, confirmTimeoutMs);
    if (ops != stackOps) free(ops);
    return rc;
}

void miter_space_bridge_preregister(const uint32_t *wids, uint32_t count) {
    if (!wids || count == 0 || count > 512) return;
    NSMutableArray<NSNumber *> *copy = [NSMutableArray arrayWithCapacity:count];
    for (uint32_t i = 0; i < count; i++) {
        if (wids[i] != 0) [copy addObject:[NSNumber numberWithUnsignedInt:wids[i]]];
    }
    if (copy.count == 0) return;
    sb_init_queues_once();
    dispatch_async(gSBBridgeQ, ^{
        @try {
            if (sb_setup_locked() != 0) return;
            NSMutableArray *lifeActs = [NSMutableArray array];
            NSMutableArray<NSNumber *> *pending = [NSMutableArray array];
            NSMutableSet<NSNumber *> *seenLocal = [NSMutableSet set];
            for (NSNumber *wn in copy) {
                if ([seenLocal containsObject:wn]) continue;
                [seenLocal addObject:wn];
                os_unfair_lock_lock(&gSBStateLock);
                BOOL seen = [gRegisteredWids containsObject:wn];
                os_unfair_lock_unlock(&gSBStateLock);
                if (!seen) {
                    [lifeActs addObject:sb_build_life_action(wn.unsignedIntValue)];
                    [pending addObject:wn];
                }
            }
            if (lifeActs.count == 0) return;
            int lrc = sb_send_actions(lifeActs);
            if (lrc == 0) {
                os_unfair_lock_lock(&gSBStateLock);
                if (gRegisteredWids) [gRegisteredWids addObjectsFromArray:pending];
                os_unfair_lock_unlock(&gSBStateLock);
            } else if (lrc == -3) {
                sb_invalidate_current_connection();
            }
        } @catch (__unused NSException *e) {}
    });
}

bool miter_space_window_in_space(uint32_t wid, uint64_t sid) {
    if (wid == 0 || sid == 0 || !pSLSCopySpaces) return false;
    int cid = sb_read_cid();
    if (cid == 0) return false;
    int32_t w = (int32_t)wid;
    int64_t s = (int64_t)sid;
    CFNumberRef wn = CFNumberCreate(kCFAllocatorDefault, kCFNumberSInt32Type, &w);
    CFNumberRef sn = CFNumberCreate(kCFAllocatorDefault, kCFNumberSInt64Type, &s);
    bool found = false;
    if (wn && sn) {
        CFArrayRef warr = CFArrayCreate(kCFAllocatorDefault, (const void *[]){wn}, 1, &kCFTypeArrayCallBacks);
        if (warr) {
            found = sb_space_list_contains(cid, warr, (CFTypeRef)sn);
            CFRelease(warr);
        }
    }
    if (wn) CFRelease(wn);
    if (sn) CFRelease(sn);
    return found;
}

void miter_space_bridge_forget(uint32_t wid) {
    // Async and serialized after prior miter_space_assign blocks on gSBBridgeQ: callers schedule this
    // after final evacuation moves so a later assign never re-registers a forgotten window.
    sb_init_queues_once();
    dispatch_async(gSBBridgeQ, ^{
        NSNumber *wn = [NSNumber numberWithUnsignedInt:wid];
        os_unfair_lock_lock(&gSBStateLock);
        if (gRegisteredWids) [gRegisteredWids removeObject:wn];
        os_unfair_lock_unlock(&gSBStateLock);
    });
}
