#ifndef G32X_IOAV_HOST_H
#define G32X_IOAV_HOST_H

#import <Foundation/Foundation.h>
#import <IOKit/IOKitLib.h>
#import <IOKit/pwr_mgt/IOPMLib.h>
#include <CommonCrypto/CommonDigest.h>
#include <dlfcn.h>
#include <errno.h>
#include <fcntl.h>
#include <poll.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <time.h>
#include <unistd.h>
#include "host_safety.h"
#include "rtk_fifo.h"
#include "sfdp_report.h"

#define G32X_ISP_ADDRESS 0x4au

typedef CFTypeRef (*AVCreate)(CFAllocatorRef, io_service_t);
typedef IOReturn (*AVEdid)(CFTypeRef, CFDataRef *);
typedef IOReturn (*AVRead)(CFTypeRef, uint32_t, uint32_t, void *, uint32_t);
typedef IOReturn (*AVWrite)(CFTypeRef, uint32_t, uint32_t, void *, uint32_t);

#ifndef G32X_TESTING
static AVCreate av_create;
static AVEdid av_edid;
#endif
static AVRead av_read;
static AVWrite av_write;
static volatile sig_atomic_t interrupted;

#ifdef G32X_TESTING
static bool (*test_load_api_fn)(void);
static NSArray<NSDictionary *> *(*test_displays_fn)(void);
static CFTypeRef (*test_open_display_fn)(NSDictionary *);
static uint64_t (*test_now_ms_fn)(void *);
static void (*test_sleep_ms_fn)(void *, unsigned);
static void (*test_usleep_fn)(useconds_t);
static IOReturn (*test_pm_create_fn)(CFStringRef, IOPMAssertionLevel, CFStringRef, IOPMAssertionID *);
static IOReturn (*test_pm_release_fn)(IOPMAssertionID);
static int (*test_renamex_np_fn)(const char *, const char *, unsigned int);
static int (*test_link_fn)(const char *, const char *);
static int (*test_unlink_fn)(const char *);
static int (*test_report_fsync_fn)(int);
static void (*test_report_reserved_fn)(void);
static bool test_skip_sigaction;
#endif

static void stop_signal(int sig) { (void)sig; interrupted = 1; }

static void install_signal_handlers(void) {
#ifdef G32X_TESTING
    if (test_skip_sigaction) return;
#endif
    struct sigaction action = {0};
    action.sa_handler = stop_signal;
    sigemptyset(&action.sa_mask);
    sigaction(SIGINT, &action, NULL);
    sigaction(SIGTERM, &action, NULL);
    sigaction(SIGHUP, &action, NULL);
}

static void check_interrupted(void) {
    if (interrupted) @throw @"Interrupted.";
}

/* A signal may arrive just before poll, or on another thread. Recheck the
 * flag on a bounded interval even when the descriptor never becomes ready. */
static bool wait_for_stdio(int fd, short events) {
    struct pollfd p = {.fd = fd, .events = events};
    while (!interrupted) {
        int rc = poll(&p, 1, 100);
        if (rc > 0) return !interrupted && !(p.revents & POLLNVAL);
        if (rc < 0 && errno != EINTR) break;
    }
    return false;
}

static int make_nonblocking(int fd) {
    int flags = fcntl(fd, F_GETFL);
    if (flags < 0 || (!(flags & O_NONBLOCK) && fcntl(fd, F_SETFL, flags | O_NONBLOCK) < 0))
        return -1;
    return flags;
}

static bool restore_stdio_flags(int fd, int flags) {
    return (flags & O_NONBLOCK) || fcntl(fd, F_SETFL, flags) == 0;
}

/* Console output can be abandoned on cancellation. The durable backup and
 * report writers deliberately finish their writes even after a signal. */
static bool write_cli_output(int fd, NSData *data) {
    struct sigaction ignore = {.sa_handler = SIG_IGN}, previous;
    sigemptyset(&ignore.sa_mask);
    if (!data || sigaction(SIGPIPE, &ignore, &previous)) return false;
    int flags = make_nonblocking(fd);
    const uint8_t *p = data.bytes;
    size_t left = data.length;
    while (flags >= 0 && left) {
        ssize_t n = write(fd, p, left);
        if (n > 0) {
            left -= (size_t)n;
            p += n;
        } else if (n < 0 && (errno == EAGAIN || errno == EWOULDBLOCK)) {
            if (!wait_for_stdio(fd, POLLOUT)) break;
        } else if (n >= 0 || errno != EINTR) break;
        if (interrupted) break;
    }
    bool restored = flags >= 0 && restore_stdio_flags(fd, flags);
    return sigaction(SIGPIPE, &previous, NULL) == 0 && restored && !left;
}

static bool print_cli_text(int fd, NSString *message) {
    return write_cli_output(fd, [message dataUsingEncoding:NSUTF8StringEncoding]);
}

static uint64_t milliseconds(void *context) {
#ifdef G32X_TESTING
    if (test_now_ms_fn) return test_now_ms_fn(context);
#endif
    (void)context;
    struct timespec t;
    clock_gettime(CLOCK_MONOTONIC, &t);
    return (uint64_t)t.tv_sec * 1000u + (uint64_t)t.tv_nsec / 1000000u;
}

static void sleep_ms(void *context, unsigned ms) {
#ifdef G32X_TESTING
    if (test_sleep_ms_fn) { test_sleep_ms_fn(context, ms); return; }
#endif
    (void)context;
    struct timespec t = {.tv_sec = ms / 1000, .tv_nsec = (long)(ms % 1000) * 1000000};
    while (nanosleep(&t, &t) && errno == EINTR) {}
}

static void delay_micros(useconds_t us) {
#ifdef G32X_TESTING
    if (test_usleep_fn) { test_usleep_fn(us); return; }
#endif
    usleep(us);
}

static IOReturn pm_create_assertion(CFStringRef type, IOPMAssertionLevel level,
                                    CFStringRef name, IOPMAssertionID *out_id) {
#ifdef G32X_TESTING
    if (test_pm_create_fn) return test_pm_create_fn(type, level, name, out_id);
#endif
    return IOPMAssertionCreateWithName(type, level, name, out_id);
}

static IOReturn pm_release_assertion(IOPMAssertionID assertion_id) {
#ifdef G32X_TESTING
    if (test_pm_release_fn) return test_pm_release_fn(assertion_id);
#endif
    return IOPMAssertionRelease(assertion_id);
}

static bool was_cancelled(void *context) { (void)context; return interrupted != 0; }

static NSString *sha_data(NSData *data) {
    unsigned char digest[CC_SHA256_DIGEST_LENGTH];
    CC_SHA256(data.bytes, (CC_LONG)data.length, digest);
    return hex_data(digest, sizeof(digest));
}

static NSString *utc_now(void) {
    NSISO8601DateFormatter *format = [NSISO8601DateFormatter new];
    return [format stringFromDate:[NSDate date]];
}

static int write_all(int fd, const void *buffer, size_t length) {
    const uint8_t *p = buffer;
    while (length) {
        ssize_t n = write(fd, p, length);
        if (n < 0 && errno == EINTR) continue;
        if (n <= 0) return -1;
        p += n;
        length -= (size_t)n;
    }
    return 0;
}

static int reserve_file(NSString *path) {
    return open(path.fileSystemRepresentation, O_CREAT | O_EXCL | O_RDWR | O_CLOEXEC, 0600);
}

static void close_partial_file(int fd, NSString *path) {
    if (fd < 0) return;
    struct stat opened, named;
    if (fstat(fd, &opened) == 0 && opened.st_size == 0) {
        const char *name = path.fileSystemRepresentation;
        if (lstat(name, &named) == 0 && named.st_dev == opened.st_dev &&
            named.st_ino == opened.st_ino && named.st_size == 0)
            unlink(name);
    } else {
        fsync(fd);
    }
    close(fd);
}

static bool valid_file_arg(NSString *raw) {
    if (!raw || raw.length == 0 || [raw hasSuffix:@"/"]) return false;
    if ([raw isEqualToString:@"~"] || [raw hasPrefix:@"~/"]) return false;
    NSString *base = raw.lastPathComponent;
    return ![base isEqualToString:@"."] && ![base isEqualToString:@".."] && ![base isEqualToString:@"/"];
}

static bool parse_u64(const char *text, bool allow_hex, unsigned long long *out) {
    if (!text || text[0] < '0' || text[0] > '9') return false;
    int base = 10;
    if (allow_hex && text[0] == '0' && (text[1] == 'x' || text[1] == 'X')) {
        if (!text[2]) return false;
        base = 16;
    }
    char *end = NULL;
    errno = 0;
    unsigned long long v = strtoull(text, &end, base);
    if (errno || !end || *end) return false;
    *out = v;
    return true;
}

static int publish_file(NSString *partial, NSString *output, NSMutableDictionary *report) {
    const char *src = partial.fileSystemRepresentation;
    const char *dst = output.fileSystemRepresentation;
    int r;
#ifdef G32X_TESTING
    r = test_renamex_np_fn ? test_renamex_np_fn(src, dst, RENAME_EXCL) : renamex_np(src, dst, RENAME_EXCL);
#else
    r = renamex_np(src, dst, RENAME_EXCL);
#endif
    if (r == 0) return 0;
    if (errno != ENOTSUP && errno != EINVAL) return -1;
#ifdef G32X_TESTING
    r = test_link_fn ? test_link_fn(src, dst) : link(src, dst);
#else
    r = link(src, dst);
#endif
    if (r != 0) return -1;
#ifdef G32X_TESTING
    r = test_unlink_fn ? test_unlink_fn(src) : unlink(src);
#else
    r = unlink(src);
#endif
    if (r != 0) report[@"partial_alias_remains"] = @YES;
    return 0;
}

/* Reserve the staging name before ISP entry. Readers of the final path see
 * either no report or the complete, synced JSON. Both names are exclusive. */
static int reserve_report(NSString *path, NSString *partial) {
    int fd = reserve_file(partial);
    if (fd < 0) return -1;
    struct stat st;
    int error = lstat(path.fileSystemRepresentation, &st) == 0 ? EEXIST : errno;
    if (error == ENOENT) {
#ifdef G32X_TESTING
        if (test_report_reserved_fn) test_report_reserved_fn();
#endif
        return fd;
    }
    close_partial_file(fd, partial);
    errno = error;
    return -1;
}

static bool names_file(NSString *path, const struct stat *file) {
    struct stat named;
    return lstat(path.fileSystemRepresentation, &named) == 0 &&
           named.st_dev == file->st_dev && named.st_ino == file->st_ino;
}

/* Consumes the exclusive descriptor. Remove our own incomplete file on failure. */
static bool save_report_stage(int fd, NSString *path, NSDictionary *report, struct stat *file) {
    if (fstat(fd, file) || !names_file(path, file)) {
        close(fd);
        return false;
    }
    NSData *json = [NSJSONSerialization dataWithJSONObject:report
                        options:NSJSONWritingPrettyPrinted | NSJSONWritingSortedKeys error:NULL];
    bool ready = json && !write_all(fd, json.bytes, json.length) && !write_all(fd, "\n", 1);
    if (ready) {
#ifdef G32X_TESTING
        ready = (test_report_fsync_fn ? test_report_fsync_fn(fd) : fsync(fd)) == 0;
#else
        ready = fsync(fd) == 0;
#endif
    }
    if (close(fd)) ready = false;
    if (!names_file(path, file)) return false;
    if (!ready) unlink(path.fileSystemRepresentation);
    return ready;
}

static bool finish_report(int fd, NSString *partial, NSString *path, NSDictionary *report) {
    /* Keep recovery metadata and the file-error outcome durable before trying
     * to publish. A failure on the destination volume can prevent any rewrite. */
    NSMutableDictionary *diagnostic = [report mutableCopy];
    NSNumber *operation = report[@"exit_code"];
    diagnostic[@"operation_exit_code"] = operation;
    diagnostic[@"exit_code"] = operation.intValue ? operation : @6;
    diagnostic[@"success"] = @NO;
    diagnostic[@"report_error"] = @"The final JSON report was not published.";
    struct stat reservation;
    if (!save_report_stage(fd, partial, diagnostic, &reservation)) return false;

    NSString *name = [NSString stringWithFormat:@".g32x-report-%@.tmp", NSUUID.UUID.UUIDString];
    NSString *temp = [path.stringByDeletingLastPathComponent stringByAppendingPathComponent:name];
    int temp_fd = reserve_file(temp);
    struct stat payload;
    if (temp_fd >= 0 && save_report_stage(temp_fd, temp, report, &payload)) {
        if (names_file(partial, &reservation) && !publish_file(temp, path, nil)) {
            if (names_file(partial, &reservation) && unlink(partial.fileSystemRepresentation))
                fprintf(stderr, "Report published. Could not remove %s\n", partial.fileSystemRepresentation);
            return true;
        }
        if (names_file(temp, &payload)) unlink(temp.fileSystemRepresentation);
    }
    if (names_file(partial, &reservation))
        fprintf(stderr, "Report retained at %s\n", partial.fileSystemRepresentation);
    return false;
}

static bool print_display_list(NSArray *inventory) {
    NSMutableData *json = [[NSJSONSerialization dataWithJSONObject:inventory
                            options:NSJSONWritingPrettyPrinted | NSJSONWritingSortedKeys error:NULL] mutableCopy];
    [json appendBytes:"\n" length:1];
    check_interrupted();
    return write_cli_output(STDOUT_FILENO, json);
}

static bool load_api(void) {
#ifdef G32X_TESTING
    return test_load_api_fn && test_load_api_fn();
#else
    void *handle = dlopen("/System/Library/Frameworks/IOKit.framework/IOKit", RTLD_NOW | RTLD_LOCAL);
    if (!handle) return false;
    av_create = (AVCreate)dlsym(handle, "IOAVServiceCreateWithService");
    av_edid = (AVEdid)dlsym(handle, "IOAVServiceCopyEDID");
    av_read = (AVRead)dlsym(handle, "IOAVServiceReadI2C");
    av_write = (AVWrite)dlsym(handle, "IOAVServiceWriteI2C");
    return av_create && av_edid && av_read && av_write;
#endif
}

static NSDictionary *describe_edid(NSData *data) {
    const uint8_t *p = data.bytes;
    const uint8_t magic[] = {0, 255, 255, 255, 255, 255, 255, 0};
    bool valid = data.length >= 128 && data.length % 128 == 0 && !memcmp(p, magic, 8);
    if (valid) {
        if (data.length < (size_t)(p[126] + 1) * 128) valid = false;
        for (size_t off = 0; off < data.length; off += 128) {
            unsigned sum = 0;
            for (size_t j = 0; j < 128; ++j) sum += p[off + j];
            if ((sum & 255) != 0) valid = false;
        }
    }
    NSMutableDictionary *d = [@{@"edid_valid": @(valid), @"edid_bytes": @(data.length),
                                @"edid_sha256": sha_data(data)} mutableCopy];
    if (data.length >= 128) {
        unsigned vendor = (p[8] << 8) | p[9];
        char manufacturer[] = {(char)('A' - 1 + ((vendor >> 10) & 31)),
                               (char)('A' - 1 + ((vendor >> 5) & 31)),
                               (char)('A' - 1 + (vendor & 31)), 0};
        d[@"manufacturer"] = [NSString stringWithUTF8String:manufacturer];
        d[@"product_id"] = @(p[10] | (p[11] << 8));
        for (size_t off = 54; off + 18 <= 126; off += 18) {
            if (!p[off] && !p[off + 1] && !p[off + 2] && p[off + 3] == 0xfc && !p[off + 4]) {
                size_t len = 13;
                for (size_t k = 0; k < 13; ++k) {
                    if (p[off + 5 + k] == '\n' || p[off + 5 + k] == '\0') { len = k; break; }
                }
                NSString *name = [[NSString alloc] initWithBytes:p + off + 5 length:len encoding:NSASCIIStringEncoding];
                if (name) d[@"name"] = [name stringByTrimmingCharactersInSet:
                                        [NSCharacterSet whitespaceAndNewlineCharacterSet]];
            }
        }
    }
    return d;
}

static NSArray<NSDictionary *> *displays(void) {
#ifdef G32X_TESTING
    return test_displays_fn ? test_displays_fn() : @[];
#else
    NSMutableArray *result = [NSMutableArray new];
    io_iterator_t iterator = IO_OBJECT_NULL;
    kern_return_t r = IOServiceGetMatchingServices(kIOMainPortDefault,
                            IOServiceMatching("DCPAVServiceProxy"), &iterator);
    if (r) return nil;
    io_service_t object;
    while ((object = IOIteratorNext(iterator))) {
        CFTypeRef location = IORegistryEntryCreateCFProperty(object, CFSTR("Location"), kCFAllocatorDefault, 0);
        bool external = location && CFGetTypeID(location) == CFStringGetTypeID() &&
                        CFEqual(location, CFSTR("External"));
        if (location) CFRelease(location);
        if (external) {
            uint64_t rid = 0;
            if (IORegistryEntryGetRegistryEntryID(object, &rid) == KERN_SUCCESS && rid != 0) {
                CFTypeRef av = av_create(kCFAllocatorDefault, object);
                CFDataRef edid = NULL;
                IOReturn status = av ? av_edid(av, &edid) : kIOReturnNotOpen;
                NSMutableDictionary *info = [@{@"service_id": [NSString stringWithFormat:@"0x%llx", (unsigned long long)rid],
                                               @"registry_id": @(rid), @"ioav_openable": (av != NULL ? @YES : @NO),
                                               @"edid_status": [NSString stringWithFormat:@"0x%08x", status]} mutableCopy];
                io_string_t registry_path;
                if (IORegistryEntryGetPath(object, kIOServicePlane, registry_path) == KERN_SUCCESS)
                    info[@"registry_path"] = [NSString stringWithUTF8String:registry_path];
                if (!status && edid && CFGetTypeID(edid) == CFDataGetTypeID())
                    [info addEntriesFromDictionary:describe_edid((__bridge NSData *)edid)];
                if (edid) CFRelease(edid);
                if (av) CFRelease(av);
                [result addObject:info];
            }
        }
        IOObjectRelease(object);
    }
    bool complete = IOIteratorIsValid(iterator);
    IOObjectRelease(iterator);
    return complete ? result : nil;
#endif
}

static CFTypeRef open_display(NSDictionary *display) {
#ifdef G32X_TESTING
    return test_open_display_fn ? test_open_display_fn(display) : NULL;
#else
    io_service_t object = IOServiceGetMatchingService(kIOMainPortDefault,
                                  IORegistryEntryIDMatching([display[@"registry_id"] unsignedLongLongValue]));
    if (!object) return NULL;
    CFTypeRef av = av_create(kCFAllocatorDefault, object);
    IOObjectRelease(object);
    if (!av) return NULL;
    /* Recheck identity on the actual connection that will be used, including
     * hot unplug/replug between list and open. Never fall back to another port. */
    CFDataRef edid = NULL;
    IOReturn status = av_edid(av, &edid);
    bool matches = !status && edid && CFGetTypeID(edid) == CFDataGetTypeID() &&
        [sha_data((__bridge NSData *)edid) isEqualToString:display[@"edid_sha256"]];
    if (edid) CFRelease(edid);
    if (!matches) { CFRelease(av); return NULL; }
    return av;
#endif
}

typedef struct {
    CFTypeRef service;
    CFDictionaryRef identity;
    int registry_lock_fd;
    uint64_t locked_registry_id;
    useconds_t delay_us;
    FILE *trace;
    uint64_t reads, writes, read_bytes, written_bytes;
    unsigned service_reopens;
    bool reset_started;
    char last_error[256];
} Native;

static void release_service_lock(Native *n) {
    if (n->registry_lock_fd < 0) return;
    close(n->registry_lock_fd);
    n->registry_lock_fd = -1;
}

/* A reset can replace the service on the same connector. Keep the old ID
 * locked until the replacement is locked and its EDID is checked. */
static bool open_locked_display(Native *n, NSDictionary *display) {
    NSNumber *registry_id = display[@"registry_id"];
    if (!registry_id) return false;
    bool reuse_lock = n->registry_lock_fd >= 0 && n->locked_registry_id == registry_id.unsignedLongLongValue;
    int fd = reuse_lock ? n->registry_lock_fd : acquire_display_lock(registry_id.stringValue);
    if (fd < 0) return false;
    CFTypeRef service = open_display(display);
    if (!service) {
        if (!reuse_lock) close(fd);
        return false;
    }
    if (n->service) CFRelease(n->service);
    if (!reuse_lock) release_service_lock(n);
    n->service = service;
    n->registry_lock_fd = fd;
    n->locked_registry_id = registry_id.unsignedLongLongValue;
    return true;
}

static bool reconnect_after_reset(Native *n) {
    NSDictionary *ident = (__bridge NSDictionary *)n->identity;
    NSString *path = ident[@"registry_path"];
    NSString *hash = ident[@"edid_sha256"];
    if (!path || !hash) return false;
    NSMutableArray *matches = [NSMutableArray new];
    for (NSDictionary *candidate in displays()) {
        if ([candidate[@"registry_path"] isEqualToString:path] &&
            [candidate[@"edid_sha256"] isEqualToString:hash]) [matches addObject:candidate];
    }
    if (matches.count != 1 || !open_locked_display(n, matches[0])) return false;
    ++n->service_reopens;
    if (n->trace) {
        fputs("{\"event\":\"reopened_same_connector_and_edid_after_reset\"}\n", n->trace);
        fflush(n->trace);
    }
    return true;
}

static void trace_io(Native *n, const char *op, uint8_t reg, const uint8_t *data,
                     size_t length, IOReturn status) {
    if (!n->trace) return;
    fprintf(n->trace, "{\"ms\":%llu,\"op\":\"%s\",\"address\":74,\"register\":%u,\"length\":%zu,\"status\":\"0x%08x\",\"prefix\":\"",
            (unsigned long long)milliseconds(NULL), op, reg, length, status);
    size_t show = length < 16 ? length : 16;
    for (size_t i = 0; i < show; ++i) fprintf(n->trace, "%02x", data[i]);
    fputs("\"}\n", n->trace);
    fflush(n->trace);
}

static int native_read(void *context, uint8_t reg, uint8_t *data, size_t length) {
    Native *n = context;
    if (n->delay_us) delay_micros(n->delay_us);
    memset(data, 0xa5, length);
    IOReturn r = av_read(n->service, G32X_ISP_ADDRESS, reg, data, (uint32_t)length);
    ++n->reads;
    trace_io(n, "read", reg, data, length, r);
    /* EE reset invalidates the Mach port on this G32X/macOS combination. Only
     * recovery status reads may reconnect, and only to the exact same connector
     * path AND EDID. Never retry a FIFO read with an uncertain cursor. */
    if (r && reg == 0x6f && n->reset_started && reconnect_after_reset(n)) {
        memset(data, 0xa5, length);
        r = av_read(n->service, G32X_ISP_ADDRESS, reg, data, (uint32_t)length);
        ++n->reads;
        trace_io(n, "read", reg, data, length, r);
    }
    if (!r) n->read_bytes += length;
    if (r) snprintf(n->last_error, sizeof(n->last_error),
                    "IOAVServiceReadI2C(4A,%02X,%zu): 0x%08x", reg, length, r);
    return r ? -1 : 0;
}

static int native_write(void *context, uint8_t reg, uint8_t value) {
    Native *n = context;
    if (n->delay_us) delay_micros(n->delay_us);
    if (reg == 0xee) n->reset_started = true;
    IOReturn r = av_write(n->service, G32X_ISP_ADDRESS, reg, &value, 1);
    ++n->writes;
    trace_io(n, "write", reg, &value, 1, r);
    if (!r) n->written_bytes += 1;
    if (r) snprintf(n->last_error, sizeof(n->last_error),
                    "IOAVServiceWriteI2C(4A,%02X,%02X): 0x%08x", reg, value, r);
    return r ? -1 : 0;
}

#ifdef G32X_ALLOW_FIFO_WRITE
static int native_write_bytes(void *context, uint8_t reg, const uint8_t *data, size_t length) {
    Native *n = context;
    if (n->delay_us) delay_micros(n->delay_us);
    uint8_t copy[256];
    if (length == 0 || length > sizeof(copy)) return -1;
    memcpy(copy, data, length);
    IOReturn r = av_write(n->service, G32X_ISP_ADDRESS, reg, copy, (uint32_t)length);
    ++n->writes;
    trace_io(n, "write_block", reg, copy, length, r);
    if (!r) n->written_bytes += length;
    if (r) snprintf(n->last_error, sizeof(n->last_error),
                    "IOAVServiceWriteI2C(4A,%02X,%zu): 0x%08x", reg, length, r);
    return r ? -1 : 0;
}
#endif

#endif
