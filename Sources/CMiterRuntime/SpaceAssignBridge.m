#import <Foundation/Foundation.h>
#include <CoreFoundation/CoreFoundation.h>
#include <dlfcn.h>
#include <mach/mach.h>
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
static void *gSBQueueKey = (void *)&gSBQueueKey;

static Class gWmxpcCls = Nil, gBSConnCls = Nil, gSnapCls = Nil, gTxCls = Nil, gActCls = Nil, gInfoCls = Nil;
static id gBSConn = nil;
static id gBSProxy = nil;
static MiterSpaceCBTarget *gCBTarget = nil;
static NSMutableSet<NSNumber *> *gRegisteredWids = nil;
static os_unfair_lock gSBStateLock = OS_UNFAIR_LOCK_INIT;
static _Atomic bool gSBInvalidated = false;
static _Atomic uint64_t gSBConnGen = 0;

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
typedef CFArrayRef (*SLSCopySpacesForWindowsFn)(int, int, CFArrayRef);
static SLSMainConnFn pSLSMainConn = NULL;
static SLSCopySpacesForWindowsFn pSLSCopySpaces = NULL;

static void sb_init_queues_once(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        gSBBridgeQ = dispatch_queue_create("miter.space-bridge", DISPATCH_QUEUE_SERIAL);
        dispatch_queue_set_specific(gSBBridgeQ, gSBQueueKey, gSBQueueKey, NULL);
        gSBCBQueue = dispatch_queue_create("miter.space-bridge.cb", DISPATCH_QUEUE_SERIAL);
        void *sl = dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight", RTLD_NOW);
        pSLSMainConn = (SLSMainConnFn)dlsym(sl, "SLSMainConnectionID");
        pSLSCopySpaces = (SLSCopySpacesForWindowsFn)dlsym(sl, "SLSCopySpacesForWindows");
    });
}

static void sb_run_on_bridge_sync(void (^work)(void)) {
    sb_init_queues_once();
    if (dispatch_get_specific(gSBQueueKey)) {
        work();
    } else {
        dispatch_sync(gSBBridgeQ, work);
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

int miter_space_assign(const uint32_t *wids, uint32_t count, uint64_t targetSid,
                       uint32_t mask, uint32_t confirmTimeoutMs) {
    if (!wids || count == 0 || count > 512) return -20;
    __block int result = -1;
    sb_run_on_bridge_sync(^{
        @try {
            int rc = sb_setup_locked();
            if (rc != 0) { result = rc; return; }

            // Register keys once per connection generation for windows not yet registered.
            NSMutableArray *lifeActs = [NSMutableArray array];
            NSMutableArray *pendingWidNums = [NSMutableArray array];
            for (uint32_t i = 0; i < count; i++) {
                uint32_t wid = wids[i];
                if (wid == 0) continue;
                NSNumber *wn = [NSNumber numberWithUnsignedInt:wid];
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
                    // Only -3 (thrown exception / broken proxy) invalidates. -4 is a 250 ms timeout on a live
                    // connection (WindowManager.app slow after wake): keep it to avoid reconnect storms.
                    if (lrc == -3) sb_invalidate_current_connection();
                    result = lrc; return;
                }
                os_unfair_lock_lock(&gSBStateLock);
                if (gRegisteredWids) [gRegisteredWids addObjectsFromArray:pendingWidNums];
                os_unfair_lock_unlock(&gSBStateLock);
            }

            NSMutableArray *assignActs = [NSMutableArray array];
            for (uint32_t i = 0; i < count; i++) {
                uint32_t wid = wids[i];
                if (wid == 0) continue;
                [assignActs addObject:sb_build_assign_action(wid, targetSid, mask)];
            }
            if (assignActs.count == 0) { result = 0; return; }
            rc = sb_send_actions(assignActs);
            if (rc != 0) {
                if (rc == -3) sb_invalidate_current_connection();
                result = rc; return;
            }

            if (confirmTimeoutMs == 0 || targetSid == 0 || !pSLSCopySpaces || !pSLSMainConn) { result = 0; return; }
            int cid = pSLSMainConn();
            if (cid == 0) { result = 1; return; }
            uint64_t deadline = clock_gettime_nsec_np(CLOCK_UPTIME_RAW) + (uint64_t)confirmTimeoutMs * 1000000ULL;
            CFTypeRef sidNum = (CFTypeRef)CFNumberCreate(kCFAllocatorDefault, kCFNumberSInt64Type, &targetSid);
            CFArrayRef *warrs = (CFArrayRef *)calloc(count, sizeof(CFArrayRef));
            int resCode = -7;   // allocation failure -> clean non-membership error, no dereference
            if (warrs && sidNum) {
                for (uint32_t i = 0; i < count; i++) {
                    int32_t w = (int32_t)wids[i];
                    CFNumberRef wn = CFNumberCreate(kCFAllocatorDefault, kCFNumberSInt32Type, &w);
                    if (wn) {
                        warrs[i] = CFArrayCreate(kCFAllocatorDefault, (const void *[]){wn}, 1, &kCFTypeArrayCallBacks);
                        CFRelease(wn);
                    }
                }
                resCode = 1;
                for (;;) {
                    BOOL allIn = YES;
                    for (uint32_t i = 0; i < count; i++) {
                        if (wids[i] == 0) continue;
                        if (!warrs[i] || !sb_space_list_contains(cid, warrs[i], sidNum)) { allIn = NO; break; }
                    }
                    if (allIn) { resCode = 0; break; }
                    if (clock_gettime_nsec_np(CLOCK_UPTIME_RAW) >= deadline) { resCode = 1; break; }
                    usleep(1000);
                }
            }
            if (warrs) {
                for (uint32_t i = 0; i < count; i++) if (warrs[i]) CFRelease(warrs[i]);
                free(warrs);
            }
            if (sidNum) CFRelease(sidNum);
            result = resCode;
            return;
        } @catch (__unused NSException *e) {
            result = -6;
        }
    });
    return result;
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
