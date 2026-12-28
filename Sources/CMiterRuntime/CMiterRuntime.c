#include "CMiterRuntime.h"

#include <AudioToolbox/AudioWorkInterval.h>
#include <fcntl.h>
#include <libproc.h>
#include <mach-o/fat.h>
#include <mach-o/loader.h>
#include <mach/mach_time.h>
#include <os/workgroup.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

_Static_assert(sizeof(os_workgroup_join_token_s) <= sizeof(miter_wg_token_t), "miter_wg_token_t too small");
_Static_assert(sizeof(miter_mt_touch_t) == 96, "miter_mt_touch_t must match MultitouchSupport 96-byte ABI");

static uint64_t ns_to_mach_ticks(uint64_t ns) {
    static mach_timebase_info_data_t tb = {0, 0};
    if (tb.denom == 0) {
        mach_timebase_info(&tb);
    }
    if (tb.numer == 0) return ns;
    return (uint64_t)((__uint128_t)ns * tb.denom / tb.numer);
}

static _Thread_local bool miter_wg_thread_joined = false;

miter_wg_t miter_wg_create(const char *name) {
    os_workgroup_interval_t wg = AudioWorkIntervalCreate(name, OS_CLOCK_MACH_ABSOLUTE_TIME, NULL);
    return (miter_wg_t)wg;
}

int miter_wg_join_current(miter_wg_t wg, miter_wg_token_t *token_out) {
    if (!wg || !token_out) return -1;
    memset(token_out, 0, sizeof(*token_out));
    int rc = os_workgroup_join((os_workgroup_t)wg, (os_workgroup_join_token_t)token_out);
    if (rc == 0) {
        miter_wg_thread_joined = true;
    }
    return rc;
}

void miter_wg_leave_current(miter_wg_t wg, miter_wg_token_t *token) {
    if (!wg || !token) return;
    os_workgroup_leave((os_workgroup_t)wg, (os_workgroup_join_token_t)token);
    miter_wg_thread_joined = false;
}

bool miter_wg_is_current_thread_joined(void) {
    return miter_wg_thread_joined;
}

int miter_wg_interval_start(miter_wg_t wg, uint64_t deadline_ns) {
    if (!wg) return -1;
    uint64_t now = mach_absolute_time();
    uint64_t deadline = now + ns_to_mach_ticks(deadline_ns);
    return os_workgroup_interval_start((os_workgroup_interval_t)wg, now, deadline, NULL);
}

int miter_wg_interval_update(miter_wg_t wg, uint64_t deadline_ns) {
    if (!wg) return -1;
    uint64_t now = mach_absolute_time();
    uint64_t deadline = now + ns_to_mach_ticks(deadline_ns);
    return os_workgroup_interval_update((os_workgroup_interval_t)wg, deadline, NULL);
}

int miter_wg_interval_finish(miter_wg_t wg) {
    if (!wg) return -1;
    return os_workgroup_interval_finish((os_workgroup_interval_t)wg, NULL);
}

dispatch_queue_t miter_wg_make_workloop(const char *label, miter_wg_t wg) {
    dispatch_workloop_t wl = dispatch_workloop_create_inactive(label);
    if (!wl) return NULL;
    dispatch_set_qos_class_floor((dispatch_object_t)wl, QOS_CLASS_USER_INTERACTIVE, 0);
    if (wg) {
        dispatch_workloop_set_os_workgroup(wl, (os_workgroup_t)wg);
    }
    dispatch_activate((dispatch_object_t)wl);
    return (dispatch_queue_t)wl;
}

void miter_workloop_sync(dispatch_queue_t queue, void (*fn)(void *), void *ctx) {
    dispatch_async_and_wait_f(queue, ctx, fn);
}

static uint32_t swap32(uint32_t v) { return __builtin_bswap32(v); }

static uint32_t parse_macho_sdk_major(int fd, off_t slice_off) {
    struct mach_header_64 hdr;
    if (pread(fd, &hdr, sizeof(hdr), slice_off) != sizeof(hdr)) return 0;
    if (hdr.magic != MH_MAGIC_64) return 0;
    uint32_t sz = hdr.sizeofcmds;
    if (sz == 0 || sz > 65536) return 0;
    uint8_t *buf = (uint8_t *)malloc(sz);
    if (!buf) return 0;
    uint32_t sdk_major = 0;
    if (pread(fd, buf, sz, slice_off + (off_t)sizeof(hdr)) == (ssize_t)sz) {
        uint32_t off = 0;
        for (uint32_t i = 0; i < hdr.ncmds && off + sizeof(struct load_command) <= sz; i++) {
            struct load_command lc;
            memcpy(&lc, buf + off, sizeof(lc));
            if (lc.cmdsize < sizeof(lc) || off + lc.cmdsize > sz) break;
            if (lc.cmd == LC_BUILD_VERSION && lc.cmdsize >= sizeof(struct build_version_command)) {
                struct build_version_command bv;
                memcpy(&bv, buf + off, sizeof(bv));
                if (bv.sdk != 0) {
                    sdk_major = (bv.sdk >> 16) & 0xFFFF;
                    break;
                }
            } else if (lc.cmd == LC_VERSION_MIN_MACOSX && lc.cmdsize >= sizeof(struct version_min_command)) {
                struct version_min_command vm;
                memcpy(&vm, buf + off, sizeof(vm));
                if (vm.sdk != 0) {
                    sdk_major = (vm.sdk >> 16) & 0xFFFF;
                    break;
                }
            }
            off += lc.cmdsize;
        }
    }
    free(buf);
    return sdk_major;
}

uint32_t miter_sdk_major_for_pid(pid_t pid) {
    char path[PROC_PIDPATHINFO_MAXSIZE];
    if (proc_pidpath(pid, path, sizeof(path)) <= 0) return 0;
    int fd = open(path, O_RDONLY);
    if (fd < 0) return 0;
    uint32_t magic = 0;
    uint32_t result = 0;
    if (pread(fd, &magic, sizeof(magic), 0) == sizeof(magic)) {
        if (magic == MH_MAGIC_64) {
            result = parse_macho_sdk_major(fd, 0);
        } else if (magic == FAT_CIGAM || magic == FAT_MAGIC) {
            struct fat_header fh;
            if (pread(fd, &fh, sizeof(fh), 0) == sizeof(fh)) {
                uint32_t nfat = (magic == FAT_CIGAM) ? swap32(fh.nfat_arch) : fh.nfat_arch;
                if (nfat > 16) nfat = 16;
                off_t chosen = -1;
                for (uint32_t i = 0; i < nfat; i++) {
                    struct fat_arch fa;
                    if (pread(fd, &fa, sizeof(fa), (off_t)sizeof(fh) + (off_t)(i * sizeof(fa))) != sizeof(fa)) break;
                    uint32_t cputype = (magic == FAT_CIGAM) ? swap32(fa.cputype) : fa.cputype;
                    uint32_t offset = (magic == FAT_CIGAM) ? swap32(fa.offset) : fa.offset;
#if defined(__arm64__)
                    if (cputype == CPU_TYPE_ARM64) { chosen = (off_t)offset; break; }
#else
                    if (cputype == CPU_TYPE_X86_64) { chosen = (off_t)offset; break; }
#endif
                    if (chosen < 0) chosen = (off_t)offset;
                }
                if (chosen >= 0) result = parse_macho_sdk_major(fd, chosen);
            }
        }
    }
    close(fd);
    return result;
}
