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
