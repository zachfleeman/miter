#include "CMiterRuntime.h"

#include <ApplicationServices/ApplicationServices.h>
#include <AudioToolbox/AudioWorkInterval.h>
#include <CoreFoundation/CoreFoundation.h>
#include <CoreGraphics/CoreGraphics.h>
#include <dlfcn.h>
#include <fcntl.h>
#include <libproc.h>
#include <mach-o/dyld.h>
#include <mach-o/fat.h>
#include <mach-o/loader.h>
#include <mach/mach.h>
#include <mach/message.h>
#include <mach/mach_time.h>
#include <os/lock.h>
#include <os/workgroup.h>
#include <pthread.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

_Static_assert(sizeof(os_workgroup_join_token_s) <= sizeof(miter_wg_token_t), "miter_wg_token_t too small");
_Static_assert(sizeof(miter_mt_touch_t) == 96, "miter_mt_touch_t must match MultitouchSupport 96-byte ABI");

static mach_timebase_info_data_t gMachTimebase = {0, 0};
static pthread_once_t gMachTimebaseOnce = PTHREAD_ONCE_INIT;

static void init_mach_timebase(void) {
    mach_timebase_info(&gMachTimebase);
}

static uint64_t ns_to_mach_ticks(uint64_t ns) {
    pthread_once(&gMachTimebaseOnce, init_mach_timebase);
    if (gMachTimebase.numer == 0 || gMachTimebase.denom == 0) return ns;
    return (uint64_t)((__uint128_t)ns * gMachTimebase.denom / gMachTimebase.numer);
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
    if (sz < sizeof(struct load_command) || sz > 65536) return 0;
    uint8_t *buf = (uint8_t *)malloc(sz);
    if (!buf) return 0;
    uint32_t sdk_major = 0;
    if (pread(fd, buf, sz, slice_off + (off_t)sizeof(hdr)) == (ssize_t)sz) {
        uint32_t off = 0;
        for (uint32_t i = 0; i < hdr.ncmds && off <= sz - sizeof(struct load_command); i++) {
            struct load_command lc;
            memcpy(&lc, buf + off, sizeof(lc));
            if (lc.cmdsize < sizeof(lc) || lc.cmdsize > sz - off) break;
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

// MARK: - Non-blocking reply-port-backed raw HIServices AX SetAttributeValue

typedef int (*RawAXSerializeFn)(CFTypeRef value, uint32_t flags, size_t hint,
                                void **ioBuf, size_t *outWritten, size_t *ioAllocSize);
typedef mach_port_t (*RawAXServerPortFn)(pid_t pid);
typedef mach_port_t (*RawAXClientPortFn)(void);

static RawAXSerializeFn gRawAXSerialize = NULL;
static RawAXServerPortFn gRawAXGetServerPort = NULL;
static RawAXClientPortFn gRawAXGetClientPort = NULL;

// Verified on macOS 27.3.1 (Build 26C91), HIServices LC_UUID 84A94587-4A5D-32A3-920B-1D8CCED50C6F.
// Offsets are relative to the HIServices Mach-O load address (vmaddr slide).
#define MITER_HISERVICES_ANCHOR_UNSLID 0x194a225d4ULL // AXUIElementSetAttributeValue
#define MITER_HISERVICES_SERV_PORT_OFF 0x194a20270ULL // getServerPortFromCache
#define MITER_HISERVICES_CLI_PORT_OFF  0x194a279c0ULL // getClientPortFromCache
#define MITER_HISERVICES_SERIALIZE_OFF 0x194a093bcULL // AXSerializeCFType

static bool raw_ax_check_hiservices_uuid(const struct mach_header_64 *mh) {
    static const uint8_t expectedUUID[16] = {
        0x84, 0xA9, 0x45, 0x87, 0x4A, 0x5D, 0x32, 0xA3, 0x92, 0x0B, 0x1D, 0x8C, 0xCE, 0xD5, 0x0C, 0x6F
    };
    const uint8_t *p = (const uint8_t *)(mh + 1);
    for (uint32_t c = 0; c < mh->ncmds; c++) {
        const struct load_command *lc = (const struct load_command *)p;
        if (lc->cmd == LC_UUID) {
            const struct uuid_command *uc = (const struct uuid_command *)lc;
            return memcmp(uc->uuid, expectedUUID, 16) == 0;
        }
        p += lc->cmdsize;
    }
    return false;
}

static os_unfair_lock gRawAXInitLock = OS_UNFAIR_LOCK_INIT;
static bool gRawAXInitDone = false;
static bool gRawAXSupportedFlag = false;

bool miter_raw_ax_supported(void) {
    os_unfair_lock_lock(&gRawAXInitLock);
    if (gRawAXInitDone) {
        bool r = gRawAXSupportedFlag;
        os_unfair_lock_unlock(&gRawAXInitLock);
        return r;
    }
    void *hi = dlopen("/System/Library/Frameworks/ApplicationServices.framework/Frameworks/HIServices.framework/HIServices", RTLD_NOW);
    if (!hi) { gRawAXInitDone = true; os_unfair_lock_unlock(&gRawAXInitLock); return false; }
    for (uint32_t i = 0; i < _dyld_image_count(); i++) {
        const char *nm = _dyld_get_image_name(i);
        if (!nm || !strstr(nm, "HIServices.framework")) continue;
        const struct mach_header_64 *mh = (const struct mach_header_64 *)_dyld_get_image_header(i);
        if (!mh || mh->magic != MH_MAGIC_64 || !raw_ax_check_hiservices_uuid(mh)) break;
        // Compute slide from dlsym anchor: dyld-cache header vmaddr_slide can differ from symbol slide.
        void *anchorSym = dlsym(hi, "AXUIElementSetAttributeValue");
        if (!anchorSym) break;
        intptr_t slide = (intptr_t)(uintptr_t)anchorSym - (intptr_t)MITER_HISERVICES_ANCHOR_UNSLID;
        RawAXServerPortFn getServ = (RawAXServerPortFn)(uintptr_t)((uint64_t)slide + MITER_HISERVICES_SERV_PORT_OFF);
        RawAXClientPortFn getCli = (RawAXClientPortFn)(uintptr_t)((uint64_t)slide + MITER_HISERVICES_CLI_PORT_OFF);
        RawAXSerializeFn ser = (RawAXSerializeFn)(uintptr_t)((uint64_t)slide + MITER_HISERVICES_SERIALIZE_OFF);
        mach_port_t cp = getCli();
        if (!cp) break;
        CGPoint probe = {123.25, 456.75};
        AXValueRef av = AXValueCreate(kAXValueCGPointType, &probe);
        if (!av) break;
        uint8_t vbuf[2048];
        void *vbp = vbuf;
        size_t written = 0, allocSz = sizeof(vbuf);
        int rc = ser((CFTypeRef)av, 0, 0, &vbp, &written, &allocSz);
        CFRelease(av);
        if (rc != 0 || vbp != vbuf || written == 0 || written > sizeof(vbuf)) break;
        gRawAXGetServerPort = getServ;
        gRawAXGetClientPort = getCli;
        gRawAXSerialize = ser;
        gRawAXSupportedFlag = true;
        break;
    }
    gRawAXInitDone = true;
    bool r = gRawAXSupportedFlag;
    os_unfair_lock_unlock(&gRawAXInitLock);
    return r;
}

typedef struct {
    os_unfair_lock lock;
    uint32_t pid;
    uint32_t elemUID;
    uint32_t tokLen;
    uint8_t tokBytes[512];
    mach_port_t serverPort;
    mach_port_t clientPort;
    mach_port_t replyPort;
    uint32_t inFlight;
    uint32_t pendingDrain;
    int32_t errorCount;
    int32_t lastError;
    uint8_t posMsg[1024];
    size_t posLen;
    size_t posValOff;
    uint8_t sizeMsg[1024];
    size_t sizeLen;
    size_t sizeValOff;
} RawAXChannel;

static bool raw_ax_build_template(RawAXChannel *c, bool isSize, mach_port_t serverPort, mach_port_t clientPort,
                                  uint32_t pid, uint32_t elemUID, const uint8_t *tokBytes, uint32_t tokLen,
                                  uint8_t *msg, size_t *outLen, size_t *outValOff) {
    double probeD[2] = {123.25, 456.75};
    AXValueRef av = AXValueCreate(isSize ? kAXValueCGSizeType : kAXValueCGPointType, probeD);
    if (!av) return false;
    uint8_t vbuf[2048];
    void *vbp = vbuf;
    size_t written = 0, allocSz = sizeof(vbuf);
    int rc = gRawAXSerialize((CFTypeRef)av, 0, 0, &vbp, &written, &allocSz);
    CFRelease(av);
    if (rc != 0 || vbp != vbuf || written == 0 || written > sizeof(vbuf)) return false;
    int found = -1;
    for (size_t o = 0; o + 16 <= written; o++) {
        if (memcmp(vbuf + o, probeD, 16) == 0) { found = (int)o; break; }
    }
    if (found < 0) return false;

    const char *attrAscii = isSize ? "AXSize" : "AXPosition";
    size_t alen = strlen(attrAscii);
    uint16_t au16[16];
    for (size_t i = 0; i < alen; i++) au16[i] = (uint16_t)(unsigned char)attrAscii[i];
    size_t aal = (alen * 2 + 3) & ~(size_t)3;
    size_t V = (0x4c + tokLen + 3) & ~(size_t)3;
    size_t offVC = V + 4 + aal;
    size_t offV = offVC + 4;
    size_t offT = offV + ((written + 3) & ~(size_t)3);
    size_t sendLen = offT + 8;
    if (sendLen > 1024) return false;

    memset(msg, 0, 1024);
    *(uint32_t *)(msg + 0x00) = (uint32_t)(MACH_MSGH_BITS(MACH_MSG_TYPE_COPY_SEND, MACH_MSG_TYPE_MAKE_SEND_ONCE) | MACH_MSGH_BITS_COMPLEX);
    *(uint32_t *)(msg + 0x04) = (uint32_t)sendLen;
    *(uint32_t *)(msg + 0x08) = serverPort;
    *(uint32_t *)(msg + 0x0c) = c->replyPort;
    *(uint32_t *)(msg + 0x14) = 860005;
    *(uint32_t *)(msg + 0x18) = 2;
    *(uint32_t *)(msg + 0x1c) = clientPort;
    msg[0x26] = 0x13;
    *(uint32_t *)(msg + 0x30) = 0x01000100u;
    memcpy(msg + 0x38, "\x00\x00\x00\x00\x01\x00\x00\x00", 8);
    *(uint32_t *)(msg + 0x40) = pid;
    *(uint32_t *)(msg + 0x44) = elemUID;
    *(uint32_t *)(msg + 0x48) = tokLen;
    memcpy(msg + 0x4c, tokBytes, tokLen);
    *(uint32_t *)(msg + V) = (uint32_t)alen;
    memcpy(msg + V + 4, au16, alen * 2);
    *(uint32_t *)(msg + offVC) = (uint32_t)written;
    memcpy(msg + offV, vbuf, written);
    *outLen = sendLen;
    *outValOff = offV + (size_t)found;
    return true;
}

static void raw_ax_drain_locked(RawAXChannel *c) {
    if (c->pendingDrain == 0) return;
    uint8_t buf[4096];
    uint32_t replies = 0;
    uint32_t total = 0;
    for (int i = 0; i < 128; i++) {
        mach_msg_return_t kr = mach_msg((mach_msg_header_t *)buf, MACH_RCV_MSG | MACH_RCV_TIMEOUT,
                                        0, sizeof(buf), c->replyPort, 0, MACH_PORT_NULL);
        if (kr != MACH_MSG_SUCCESS) break;
        mach_msg_header_t *h = (mach_msg_header_t *)buf;
        if (!(h->msgh_bits & MACH_MSGH_BITS_COMPLEX) && h->msgh_size >= 40 && h->msgh_id == 860105) {
            int32_t axErr = 0;
            memcpy(&axErr, buf + 36, sizeof(axErr));
            if (axErr != 0) {
                c->errorCount++;
                c->lastError = axErr;
            }
            replies++;
        }
        mach_msg_destroy(h);
        total++;
    }
    if (c->inFlight >= replies) c->inFlight -= replies;
    else c->inFlight = 0;
    if (c->pendingDrain >= total) c->pendingDrain -= total;
    else c->pendingDrain = 0;
}

miter_raw_ax_chan_t miter_raw_ax_chan_create(void *axElementRef) {
    if (!axElementRef || !miter_raw_ax_supported()) return NULL;
    if (CFGetTypeID((CFTypeRef)axElementRef) != AXUIElementGetTypeID()) return NULL;
    const uint8_t *eb = (const uint8_t *)axElementRef;
    uint32_t pid = *(const uint32_t *)(eb + 0x10);
    uint32_t elemUID = *(const uint32_t *)(eb + 0x18);
    CFDataRef tok = *(CFDataRef *)(eb + 0x20);
    if (pid == 0 || !tok || CFGetTypeID(tok) != CFDataGetTypeID()) return NULL;
    CFIndex tokLenCF = CFDataGetLength(tok);
    if (tokLenCF <= 0 || tokLenCF > 512) return NULL;
    uint32_t tokLen = (uint32_t)tokLenCF;
    uint8_t tokCopy[512];
    CFDataGetBytes(tok, CFRangeMake(0, tokLenCF), tokCopy);

    mach_port_t sp = gRawAXGetServerPort((pid_t)pid);
    mach_port_t cp = gRawAXGetClientPort();
    if (!sp || !cp) return NULL;

    // Hold our own +1 send reference on serverPort so HIServices's cache invalidation cannot
    // deallocate the port name and let XNU recycle it to an unrelated port (DEAD_NAME stays pinned).
    if (mach_port_mod_refs(mach_task_self(), sp, MACH_PORT_RIGHT_SEND, 1) != KERN_SUCCESS) return NULL;

    RawAXChannel *c = (RawAXChannel *)calloc(1, sizeof(RawAXChannel));
    if (!c) {
        mach_port_mod_refs(mach_task_self(), sp, MACH_PORT_RIGHT_SEND, -1);
        return NULL;
    }
    c->pid = pid;
    c->elemUID = elemUID;
    c->tokLen = tokLen;
    memcpy(c->tokBytes, tokCopy, tokLen);
    c->serverPort = sp;
    c->clientPort = cp;
    c->replyPort = MACH_PORT_NULL;
    if (mach_port_allocate(mach_task_self(), MACH_PORT_RIGHT_RECEIVE, &c->replyPort) != KERN_SUCCESS) {
        mach_port_mod_refs(mach_task_self(), c->serverPort, MACH_PORT_RIGHT_SEND, -1);
        free(c);
        return NULL;
    }
    if (!raw_ax_build_template(c, false, sp, cp, pid, elemUID, tokCopy, tokLen, c->posMsg, &c->posLen, &c->posValOff) ||
        !raw_ax_build_template(c, true, sp, cp, pid, elemUID, tokCopy, tokLen, c->sizeMsg, &c->sizeLen, &c->sizeValOff)) {
        mach_port_mod_refs(mach_task_self(), c->replyPort, MACH_PORT_RIGHT_RECEIVE, -1);
        mach_port_mod_refs(mach_task_self(), c->serverPort, MACH_PORT_RIGHT_SEND, -1);
        free(c);
        return NULL;
    }
    return (miter_raw_ax_chan_t)c;
}

void miter_raw_ax_chan_destroy(miter_raw_ax_chan_t ch) {
    RawAXChannel *c = (RawAXChannel *)ch;
    if (!c) return;
    os_unfair_lock_lock(&c->lock);
    mach_port_t rp = c->replyPort;
    c->replyPort = MACH_PORT_NULL;
    os_unfair_lock_unlock(&c->lock);
    if (rp != MACH_PORT_NULL) mach_port_mod_refs(mach_task_self(), rp, MACH_PORT_RIGHT_RECEIVE, -1);
    if (c->serverPort != MACH_PORT_NULL) {
        mach_port_deallocate(mach_task_self(), c->serverPort);
    }
    free(c);
}

bool miter_raw_ax_chan_matches(miter_raw_ax_chan_t ch, void *axElementRef) {
    RawAXChannel *c = (RawAXChannel *)ch;
    if (!c || !axElementRef) return false;
    if (CFGetTypeID((CFTypeRef)axElementRef) != AXUIElementGetTypeID()) return false;
    const uint8_t *eb = (const uint8_t *)axElementRef;
    uint32_t pid = *(const uint32_t *)(eb + 0x10);
    uint32_t elemUID = *(const uint32_t *)(eb + 0x18);
    if (pid != c->pid || elemUID != c->elemUID) return false;
    CFDataRef tok = *(CFDataRef *)(eb + 0x20);
    if (!tok || CFGetTypeID(tok) != CFDataGetTypeID()) return false;
    if (CFDataGetLength(tok) != (CFIndex)c->tokLen) return false;
    return memcmp(CFDataGetBytePtr(tok), c->tokBytes, c->tokLen) == 0;
}

int miter_raw_ax_chan_send(miter_raw_ax_chan_t ch, int kind, double a, double b, uint32_t timeout_ms) {
    RawAXChannel *c = (RawAXChannel *)ch;
    if (!c) return -1;
    os_unfair_lock_lock(&c->lock);
    if (c->replyPort == MACH_PORT_NULL || c->serverPort == MACH_PORT_NULL) {
        os_unfair_lock_unlock(&c->lock);
        return -1;
    }
    raw_ax_drain_locked(c);
    const uint8_t *tmpl = kind == 1 ? c->sizeMsg : c->posMsg;
    size_t ml = kind == 1 ? c->sizeLen : c->posLen;
    size_t vo = kind == 1 ? c->sizeValOff : c->posValOff;
    // mach_msg pseudo-copyout mutates the caller buffer on timeout/interrupt; never send from templates.
    _Alignas(8) uint8_t tx[1024];
    memcpy(tx, tmpl, ml);
    double ds[2] = {a, b};
    memcpy(tx + vo, ds, 16);
    mach_msg_header_t *h = (mach_msg_header_t *)tx;
    h->msgh_bits = (uint32_t)(MACH_MSGH_BITS(MACH_MSG_TYPE_COPY_SEND, MACH_MSG_TYPE_MAKE_SEND_ONCE) | MACH_MSGH_BITS_COMPLEX);
    h->msgh_size = (mach_msg_size_t)ml;
    h->msgh_remote_port = c->serverPort;
    h->msgh_local_port = c->replyPort;
    *(uint32_t *)(tx + 0x18) = 2;
    *(uint32_t *)(tx + 0x1c) = c->clientPort;
    tx[0x26] = MACH_MSG_TYPE_COPY_SEND;
    mach_msg_return_t kr = mach_msg(h, MACH_SEND_MSG | MACH_SEND_TIMEOUT,
                                    (mach_msg_size_t)ml, 0, MACH_PORT_NULL, timeout_ms, MACH_PORT_NULL);
    if (kr == MACH_MSG_SUCCESS) {
        c->inFlight++;
        c->pendingDrain++;
    } else if (kr == MACH_SEND_TIMED_OUT || kr == MACH_SEND_INTERRUPTED) {
        // mach_msg pseudo-copyout replaces msgh_local_port with a send-once right and moves descriptor rights.
        // mach_msg_destroy frees moved body descriptors but leaves header ports to us.
        mach_port_t lp = h->msgh_local_port;
        uint32_t localDisp = (h->msgh_bits >> 8) & 0xffu;
        mach_msg_destroy(h);
        if (lp != MACH_PORT_NULL && lp != c->replyPort && localDisp == MACH_MSG_TYPE_MOVE_SEND_ONCE) {
            mach_port_mod_refs(mach_task_self(), lp, MACH_PORT_RIGHT_SEND_ONCE, -1);
            c->pendingDrain++;   // deallocating send-once enqueues MACH_NOTIFY_SEND_ONCE (71) on replyPort
        }
    } else {
        c->errorCount++;
        c->lastError = (int32_t)kr;
    }
    os_unfair_lock_unlock(&c->lock);
    return (int)kr;
}

void miter_raw_ax_chan_poll(miter_raw_ax_chan_t ch, int32_t *outInFlight, int32_t *outErrorCount, int32_t *outLastError) {
    RawAXChannel *c = (RawAXChannel *)ch;
    if (!c) {
        if (outInFlight) *outInFlight = 0;
        if (outErrorCount) *outErrorCount = 0;
        if (outLastError) *outLastError = 0;
        return;
    }
    os_unfair_lock_lock(&c->lock);
    if (c->replyPort != MACH_PORT_NULL) raw_ax_drain_locked(c);
    int32_t inf = (int32_t)c->inFlight, errs = c->errorCount, last = c->lastError;
    os_unfair_lock_unlock(&c->lock);
    if (outInFlight) *outInFlight = inf;
    if (outErrorCount) *outErrorCount = errs;
    if (outLastError) *outLastError = last;
}
