#ifndef CMITER_RUNTIME_H
#define CMITER_RUNTIME_H

#include <dispatch/dispatch.h>
#include <stdbool.h>
#include <stdint.h>
#include <sys/types.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef void *miter_wg_t;

/// Opaque storage for `os_workgroup_join_token_s` (avoids OS_REFINED_FOR_SWIFT visibility issues).
typedef struct {
    uint64_t opaque[8];
} miter_wg_token_t;

/// Creates an AudioWorkInterval (`os_workgroup_interval_t`) using `OS_CLOCK_MACH_ABSOLUTE_TIME`.
miter_wg_t _Nullable miter_wg_create(const char * _Nonnull name);

/// Joins the calling thread to `wg` (sets thread-local joined state).
int miter_wg_join_current(miter_wg_t _Nonnull wg, miter_wg_token_t * _Nonnull token_out);

/// Leaves `wg` on the calling thread using the matching token.
void miter_wg_leave_current(miter_wg_t _Nonnull wg, miter_wg_token_t * _Nonnull token);

/// True if the calling thread joined the workgroup via `miter_wg_join_current`.
bool miter_wg_is_current_thread_joined(void);

/// Starts a workgroup interval from now until `now + deadline_ns` (must be called on a member thread).
int miter_wg_interval_start(miter_wg_t _Nonnull wg, uint64_t deadline_ns);

/// Updates an active workgroup interval's deadline to `now + deadline_ns` (must be called on a member thread).
int miter_wg_interval_update(miter_wg_t _Nonnull wg, uint64_t deadline_ns);

/// Finishes an active workgroup interval (must be called on a member thread).
int miter_wg_interval_finish(miter_wg_t _Nonnull wg);

/// Creates an activated `dispatch_workloop_t` (a `dispatch_queue_t` subclass) with a
/// `QOS_CLASS_USER_INTERACTIVE` floor associated with `wg` via `dispatch_workloop_set_os_workgroup`.
DISPATCH_RETURNS_RETAINED
dispatch_queue_t _Nullable miter_wg_make_workloop(const char * _Nonnull label, miter_wg_t _Nullable wg);

/// Runs `fn(ctx)` synchronously on a `dispatch_workloop_t` using `dispatch_async_and_wait_f`
/// (`dispatch_sync` is disallowed on workloops).
void miter_workloop_sync(dispatch_queue_t _Nonnull queue, void (* _Nonnull fn)(void * _Nullable), void * _Nullable ctx);

/// ABI struct returned by `SLSDisplayGetRefreshTiming(displayID)` (mach ticks).
typedef struct {
    uint64_t priorVBL;
    uint64_t delta;
} miter_refresh_timing_t;

/// Reads the linked macOS SDK major version (e.g., 26, 27, 15) from the Mach-O header of `pid`'s
/// executable (`LC_BUILD_VERSION` / `LC_VERSION_MIN_MACOSX`). Returns 0 if unreadable.
uint32_t miter_sdk_major_for_pid(pid_t pid);
/// True only when this process's HIServices image matches the LC_UUID whose internal raw-AX
/// IPC offsets were verified (macOS 27.3.1 `26C91`) and `AXSerializeCFType`/port lookup initialize.
/// Cached after first call. When false, callers must use public `AXUIElementSetAttributeValue`.
bool miter_raw_ax_supported(void);

typedef void *miter_raw_ax_chan_t;

/// Creates a reply-port-backed raw AX SetAttributeValue channel for an `AXUIElementRef` (opaque ptr).
/// Prebuilds `AXPosition` and `AXSize` MIG messages (`msgh_id` 860005) using standard HIServices
/// `MAKE_SEND_ONCE` reply semantics. Returns NULL if the element layout/serialization is unsupported.
miter_raw_ax_chan_t _Nullable miter_raw_ax_chan_create(void * _Nonnull axElementRef);

/// Releases the channel's reply port receive right and buffers. NOT safe concurrently with `send`/`poll`:
/// caller MUST serialize destruction with all users of this channel (Miter confines all lifecycle and
/// send/poll operations to the owning `AppWorker.queue` after any parallel batch's `concurrentPerform` barrier).
void miter_raw_ax_chan_destroy(miter_raw_ax_chan_t _Nonnull ch);

/// True when the channel belongs to the given live `AXUIElementRef` (`pid`, `elemUID`, and element token bytes match).
bool miter_raw_ax_chan_matches(miter_raw_ax_chan_t _Nonnull ch, void * _Nonnull axElementRef);

/// Sends one prebuilt `AXPosition` (kind 0) or `AXSize` (kind 1) value with `(a, b)`.
/// Uses `MACH_SEND_MSG | MACH_SEND_TIMEOUT` with `timeout_ms` (pass 0 for pure non-blocking sends) on a
/// stack copy of the template (so pseudo-copyout on timeout never mutates persistent templates).
/// Automatically drains already-arrived replies non-blockingly before sending.
/// Returns the `mach_msg` return code (`0` = `MACH_MSG_SUCCESS`, `0x10000004` = timed out/full).
int miter_raw_ax_chan_send(miter_raw_ax_chan_t _Nonnull ch, int kind, double a, double b, uint32_t timeout_ms);

/// Non-blockingly drains completed replies on the channel's reply port. Updates `inFlight`
/// (`sends - replies`), cumulative error-reply count, and last non-zero `AXError` (`0` when none).
void miter_raw_ax_chan_poll(miter_raw_ax_chan_t _Nonnull ch,
                            int32_t * _Nullable outInFlight,
                            int32_t * _Nullable outErrorCount,
                            int32_t * _Nullable outLastError);

// MARK: WindowManager Space-membership assignment bridge (macOS 27.3+ private Space placement)

/// Sets the shared `AudioWorkInterval` workgroup for the Space-assignment bridge queues (call once at startup).
void miter_space_bridge_set_workgroup(miter_wg_t _Nullable wg);

/// True when `WindowManagement.framework` / `FrontBoard.framework` classes & selectors used by
/// the `com.apple.windowmanager.server` transaction bridge are present. Cached/serialized.
bool miter_space_bridge_available(void);

/// Sets up (or reuses) the shared FrontBoard `BSServiceConnection` to `com.apple.windowmanager.server`.
/// Returns 0 on success, negative error otherwise. Thread-safe; serialized internally.
int miter_space_bridge_setup(void);

/// One per-window Space assignment entry for `miter_space_assign_batch`.
typedef struct {
    uint32_t wid;
    uint64_t targetSid;
    uint32_t mask;
} miter_space_op_t;

/// Assigns `count` windows to (possibly heterogeneous) target Spaces in ONE `WMXPCWindowTransaction`
/// via `WindowManager.app`. Registers any unregistered `wid` keys first in a batched lifecycle txn.
/// Return codes:
/// - `0`: verified success (or sent with `confirmTimeoutMs == 0`)
/// - `1`: assign sent & acked, confirmation poll timed out
/// - `-2`, `-3`, `-6`, `-13`, `-14`, `-15`, `-20`: failed before any assign was sent (safe to roll back;
///   `-13`/`-14`/`-15` are lifecycle-registration failures before any assign was sent)
/// - `-5`: server NSError reply (life error returned as `-15` before assign; `-5` only from assign itself — do not blind-rollback mixed batches)
/// - `-4`: assign XPC reply timed out (may still land)
/// - `-7`: post-send confirmation allocation/exception failure (assign already acked)
int miter_space_assign_batch(const miter_space_op_t * _Nonnull ops, uint32_t count, uint32_t confirmTimeoutMs);

/// Convenience single-target wrapper around `miter_space_assign_batch`.
int miter_space_assign(const uint32_t * _Nonnull wids, uint32_t count, uint64_t targetSid,
                       uint32_t mask, uint32_t confirmTimeoutMs);

/// Asynchronously pre-registers lifecycle keys for `wids` on the bridge queue (off the hot switch path).
void miter_space_bridge_preregister(const uint32_t * _Nonnull wids, uint32_t count);

/// Queries whether `wid` is currently in `sid` (`SLSCopySpacesForWindows` mask `0xf`) using the
/// bridge's dedicated read-only SkyLight connection (never contends on `SLSMainConnectionID`).
bool miter_space_window_in_space(uint32_t wid, uint64_t sid);

/// Drops cached lifecycle registration for `wid` (call asynchronously after final evacuation).
void miter_space_bridge_forget(uint32_t wid);

/// ABI struct for `MultitouchSupport.framework` contact frame callbacks (96 bytes on 64-bit macOS).
typedef struct {
    float x;
    float y;
} miter_mt_point_t;

typedef struct {
    miter_mt_point_t pos;
    miter_mt_point_t vel;
} miter_mt_readout_t;

typedef struct {
    int32_t frame;
    double timestamp;
    int32_t identifier;
    int32_t state;
    int32_t fingerID;
    int32_t handID;
    miter_mt_readout_t normalized;
    float size;
    int32_t zero1;
    float angle;
    float majorAxis;
    float minorAxis;
    miter_mt_readout_t absolute;
    int32_t zero2[2];
    float density;
} miter_mt_touch_t;

#ifdef __cplusplus
}
#endif

#endif /* CMITER_RUNTIME_H */
