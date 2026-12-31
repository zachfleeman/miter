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
static int gSBClassState = 0;   // 0 = unprobed, 1 = all classes/selectors verified, -1 = unavailable
static id gBSConn = nil;
static id gBSProxy = nil;
static MiterSpaceCBTarget *gCBTarget = nil;
static NSMutableSet<NSNumber *> *gRegisteredWids = nil;
static os_unfair_lock gSBStateLock = OS_UNFAIR_LOCK_INIT;
static _Atomic bool gSBInvalidated = false;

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
    // Only set gSBClassState after ALL required classes and selectors pass so a partial lookup
    // failure never turns into a later false "available" from one non-nil cached Class.
    if (gSBClassState != 0) return gSBClassState == 1;
    dlopen("/System/Library/PrivateFrameworks/WindowManagement.framework/WindowManagement", RTLD_NOW);
    dlopen("/System/Library/PrivateFrameworks/FrontBoard.framework/FrontBoard", RTLD_NOW);
    gWmxpcCls = NSClassFromString(@"WMXPCInterface");
    gBSConnCls = NSClassFromString(@"BSServiceConnection");
    gSnapCls = NSClassFromString(@"WMWindowPropertySnapshot");
    gTxCls = NSClassFromString(@"WMXPCWindowTransaction");
    gActCls = NSClassFromString(@"WMXPCWindowTransactionAction");
    gInfoCls = NSClassFromString(@"_WMAssignToSpacesActionInfo");
    bool ok = gWmxpcCls && gBSConnCls && gSnapCls && gTxCls && gActCls && gInfoCls
        && [gWmxpcCls respondsToSelector:@selector(appServiceEndpoint)]
        && [gWmxpcCls respondsToSelector:@selector(serviceInterface)]
        && [gBSConnCls respondsToSelector:@selector(connectionWithEndpoint:)];
    gSBClassState = ok ? 1 : -1;
    return ok;
}

bool miter_space_bridge_available(void) {
    __block BOOL ok = NO;
    sb_run_on_bridge_sync(^{
        @try { ok = sb_classes_present(); } @catch (__unused NSException *e) { ok = NO; }
    });
    return ok;
}

@interface SBSemBox : NSObject
@property(nonatomic) dispatch_semaphore_t sem;
@property(nonatomic) BOOL done;
@property(nonatomic) BOOL hasErr;
@end
@implementation SBSemBox
@end

static int sb_send_actions(NSArray *acts) {
    if (!gBSProxy) return -1;
    id txn = [[gTxCls alloc] init];
    ((void (*)(id, SEL, id))objc_msgSend)(txn, @selector(setActions:), acts);
    SBSemBox *box = [SBSemBox new];
    box.sem = dispatch_semaphore_create(0);
    void (^cb)(id) = ^(id arg) {
        box.hasErr = (arg != nil);
        box.done = YES;
        dispatch_semaphore_signal(box.sem);
    };
    @try {
        ((void (*)(id, SEL, id, id))objc_msgSend)(gBSProxy, @selector(handleXPCWindowTransaction:completionHandler:), txn, cb);
    } @catch (__unused NSException *e) {
        return -3;
    }
    dispatch_semaphore_wait(box.sem, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.25 * NSEC_PER_SEC)));
    if (!box.done) return -4;
    return box.hasErr ? -5 : 0;
}

static id sb_build_life_action(uint32_t wid) {
    NSString *key = [NSString stringWithFormat:@"miter.space.wid.%u", wid];
    id snap = ((id (*)(id, SEL, id))objc_msgSend)([gSnapCls alloc], @selector(initWithWindowIdentifier:), key);
    ((void (*)(id, SEL, uint32_t))objc_msgSend)(snap, @selector(setCGWindowID:), wid);
    ((void (*)(id, SEL, uint64_t))objc_msgSend)(snap, @selector(setValidProperties:), (uint64_t)0x40);
    return ((id (*)(id, SEL, int64_t, id, id))objc_msgSend)([gActCls alloc], @selector(initLifecycleActionWithType:properties:fences:), (int64_t)2, snap, nil);
}

static id sb_build_assign_action(uint32_t wid, uint64_t targetSid, uint32_t mask) {
    NSString *key = [NSString stringWithFormat:@"miter.space.wid.%u", wid];
    NSMutableSet<NSNumber *> *ss = [NSMutableSet set];
    if (targetSid != 0) [ss addObject:[NSNumber numberWithUnsignedLongLong:targetSid]];
    id info = ((id (*)(id, SEL, id, id, unsigned int))objc_msgSend)([gInfoCls alloc],
        @selector(initWithWindowID:spaces:removingFromSpacesMatching:), key, ss, mask);
    return ((id (*)(id, SEL, id, id))objc_msgSend)([gActCls alloc],
        @selector(initWithAssignToSpacesActionInfo:fences:), info, nil);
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

        // Tear down previous connection state on the old bridge (if any) and build fresh.
        os_unfair_lock_lock(&gSBStateLock);
        if (gBSConn) {
            @try { ((void (*)(id, SEL))objc_msgSend)(gBSConn, @selector(invalidate)); } @catch (__unused NSException *e) {}
        }
        gBSConn = nil; gBSProxy = nil;
        atomic_store(&gSBInvalidated, false);
        os_unfair_lock_unlock(&gSBStateLock);

        MiterSpaceCBTarget *target = [MiterSpaceCBTarget new];
        id conn = ((id (*)(Class, SEL, id))objc_msgSend)(gBSConnCls, @selector(connectionWithEndpoint:), ep);
        if (!conn) return -2;
        dispatch_queue_t cbq = gSBCBQueue;
        ((void (*)(id, SEL, id))objc_msgSend)(conn, @selector(configureConnection:), ^(id cfg){
            ((void (*)(id, SEL, id))objc_msgSend)(cfg, @selector(setInterface:), iface);
            ((void (*)(id, SEL, id))objc_msgSend)(cfg, @selector(setInterfaceTarget:), target);
            ((void (*)(id, SEL, id))objc_msgSend)(cfg, @selector(setTargetQueue:), cbq);
            ((void (*)(id, SEL, id))objc_msgSend)(cfg, @selector(setInvalidationHandler:), ^{ atomic_store(&gSBInvalidated, true); });
            ((void (*)(id, SEL, id))objc_msgSend)(cfg, @selector(setInterruptionHandler:), ^{ atomic_store(&gSBInvalidated, true); });
        });
        ((void (*)(id, SEL))objc_msgSend)(conn, @selector(activate));
        id proxy = ((id (*)(id, SEL))objc_msgSend)(conn, @selector(remoteTarget));
        if (!proxy) return -2;

        os_unfair_lock_lock(&gSBStateLock);
        gCBTarget = target;
        gBSConn = conn;
        gBSProxy = proxy;
        gRegisteredWids = [NSMutableSet set];
        atomic_store(&gSBInvalidated, false);
        os_unfair_lock_unlock(&gSBStateLock);
        return 0;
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
                if (lrc != 0) { result = lrc; return; }
                os_unfair_lock_lock(&gSBStateLock);
                [gRegisteredWids addObjectsFromArray:pendingWidNums];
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
            if (rc != 0) { result = rc; return; }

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
    sb_run_on_bridge_sync(^{
        NSNumber *wn = [NSNumber numberWithUnsignedInt:wid];
        os_unfair_lock_lock(&gSBStateLock);
        [gRegisteredWids removeObject:wn];
        os_unfair_lock_unlock(&gSBStateLock);
    });
}
