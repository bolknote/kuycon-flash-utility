#import <Foundation/Foundation.h>
#import <IOKit/IOKitLib.h>
#import <IOKit/pwr_mgt/IOPMLib.h>
#include <CommonCrypto/CommonDigest.h>
#include <dlfcn.h>
#include <errno.h>
#include <fcntl.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/file.h>
#include <sys/stat.h>
#include <time.h>
#include <unistd.h>
#include "rtk_flash.h"
#include "host_safety.h"
#include "sfdp_report.h"

#define MAX_PRESERVE_RANGES 32
#define G32X_SETTINGS_BANK_OFFSET 0x1a0000u
#define G32X_SETTINGS_BANK_LENGTH 0x010000u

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
static bool test_skip_sigaction;
#endif

static void stop_signal(int sig) { (void)sig; interrupted = 1; }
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
static uint16_t sum16_data(NSData *data) {
    const uint8_t *p = data.bytes;
    uint32_t sum = 0;
    for (size_t i = 0; i < data.length; ++i) sum += p[i];
    return (uint16_t)(sum & 0xffffu);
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
    const uint8_t magic[] = {0,255,255,255,255,255,255,0};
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
            if (!p[off] && !p[off+1] && !p[off+2] && p[off+3] == 0xfc && !p[off+4]) {
                size_t len = 13;
                for (size_t k = 0; k < 13; ++k) {
                    if (p[off+5+k] == '\n' || p[off+5+k] == '\0') { len = k; break; }
                }
                NSString *name = [[NSString alloc] initWithBytes:p+off+5 length:len encoding:NSASCIIStringEncoding];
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
    if (r) return result;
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
    IOObjectRelease(iterator);
    return result;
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
    int legacy_lock_fd;
    uint64_t locked_registry_id;
    useconds_t delay_us;
    FILE *trace;
    uint64_t reads, writes, read_bytes, written_bytes;
    unsigned service_reopens;
    bool reset_started;
    char last_error[256];
} Native;

static bool open_locked_display(Native *n, NSDictionary *display) {
    NSNumber *registry_id = display[@"registry_id"];
    if (!registry_id) return false;
    bool reuse_lock = n->registry_lock_fd >= 0 && n->locked_registry_id == registry_id.unsignedLongLongValue;
    int fd = reuse_lock ? n->registry_lock_fd : acquire_display_lock(registry_id.stringValue);
    if (fd < 0) return false;
    int legacy = reuse_lock ? n->legacy_lock_fd : acquire_legacy_lock(registry_id.stringValue);
    if (legacy < 0) { if (!reuse_lock) close(fd); return false; }
    CFTypeRef service = open_display(display);
    if (!service) {
        if (!reuse_lock) { close(legacy); close(fd); }
        return false;
    }
    if (n->service) CFRelease(n->service);
    if (!reuse_lock && n->registry_lock_fd >= 0) { close(n->legacy_lock_fd); close(n->registry_lock_fd); }
    n->legacy_lock_fd = legacy;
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
    IOReturn r = av_read(n->service, RTK_FLASH_ISP_ADDRESS, reg, data, (uint32_t)length);
    ++n->reads;
    trace_io(n, "read", reg, data, length, r);
    if (r && reg == 0x6f && n->reset_started && reconnect_after_reset(n)) {
        memset(data, 0xa5, length);
        r = av_read(n->service, RTK_FLASH_ISP_ADDRESS, reg, data, (uint32_t)length);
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
    IOReturn r = av_write(n->service, RTK_FLASH_ISP_ADDRESS, reg, &value, 1);
    ++n->writes;
    trace_io(n, "write", reg, &value, 1, r);
    if (!r) n->written_bytes += 1;
    if (r) snprintf(n->last_error, sizeof(n->last_error),
                    "IOAVServiceWriteI2C(4A,%02X,%02X): 0x%08x", reg, value, r);
    return r ? -1 : 0;
}

static int native_write_bytes(void *context, uint8_t reg, const uint8_t *data, size_t length) {
    Native *n = context;
    if (n->delay_us) delay_micros(n->delay_us);
    uint8_t copy[RTK_FLASH_PAGE_SIZE];
    if (length == 0 || length > sizeof(copy)) return -1;
    memcpy(copy, data, length);
    IOReturn r = av_write(n->service, RTK_FLASH_ISP_ADDRESS, reg, copy, (uint32_t)length);
    ++n->writes;
    trace_io(n, "write_block", reg, copy, length, r);
    if (!r) n->written_bytes += length;
    if (r) snprintf(n->last_error, sizeof(n->last_error),
                    "IOAVServiceWriteI2C(4A,%02X,%zu): 0x%08x", reg, length, r);
    return r ? -1 : 0;
}

typedef struct { uint8_t *buf; uint32_t capacity, done; } MemSink;
static int mem_sink(void *ctx, uint32_t offset, const uint8_t *data, size_t len) {
    MemSink *m = ctx;
    if (offset != m->done || len > m->capacity - m->done) return -1;
    memcpy(m->buf + offset, data, len);
    m->done += (uint32_t)len;
    return 0;
}

static bool valid_file_arg(NSString *raw) {
    if (!raw || raw.length == 0 || [raw hasSuffix:@"/"]) return false;
    if ([raw isEqualToString:@"~"] || [raw hasPrefix:@"~/"]) return false;
    NSString *base = raw.lastPathComponent;
    return ![base isEqualToString:@"."] && ![base isEqualToString:@".."] && ![base isEqualToString:@"/"];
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

static bool parse_range(const char *text, RtkFlashRange *out) {
    const char *colon = strchr(text, ':');
    if (!colon || colon == text || !colon[1]) return false;
    char left[64];
    size_t llen = (size_t)(colon - text);
    if (llen >= sizeof(left)) return false;
    memcpy(left, text, llen);
    left[llen] = 0;
    unsigned long long off = 0, len = 0;
    if (!parse_u64(left, true, &off) || !parse_u64(colon + 1, true, &len)) return false;
    if (len == 0 || off >= RTK_FLASH_MAX_CAPACITY || len > RTK_FLASH_MAX_CAPACITY - off ||
        (off & (RTK_FLASH_SECTOR_SIZE - 1u)) != 0 || (len & (RTK_FLASH_SECTOR_SIZE - 1u)) != 0)
        return false;
    out->offset = (uint32_t)off;
    out->length = (uint32_t)len;
    return true;
}

static NSDictionary *read_report(NSString *path) {
    struct stat st;
    if (stat(path.fileSystemRepresentation, &st) || !S_ISREG(st.st_mode) ||
        st.st_size <= 0 || st.st_size > 1024 * 1024)
        @throw [NSString stringWithFormat:@"Unreadable or oversized report: %@", path];
    NSData *data = [NSData dataWithContentsOfFile:path];
    id obj = data && data.length <= 1024 * 1024 ?
        [NSJSONSerialization JSONObjectWithData:data options:0 error:NULL] : nil;
    if (![obj isKindOfClass:NSDictionary.class])
        @throw [NSString stringWithFormat:@"Invalid JSON report: %@", path];
    return obj;
}

static int hex_digit(unichar c) {
    if (c >= '0' && c <= '9') return c - '0';
    if (c >= 'a' && c <= 'f') return 10 + c - 'a';
    if (c >= 'A' && c <= 'F') return 10 + c - 'A';
    return -1;
}

static bool read_hex(NSString *hex, uint8_t *bytes, size_t len) {
    if (![hex isKindOfClass:NSString.class] || hex.length != 2 * len) return false;
    for (size_t i = 0; i < len; ++i) {
        int hi = hex_digit([hex characterAtIndex:2*i]);
        int lo = hex_digit([hex characterAtIndex:2*i+1]);
        if (hi < 0 || lo < 0) return false;
        bytes[i] = (uint8_t)(hi * 16 + lo);
    }
    return true;
}

static uint32_t offline_erase_unit(NSString *dump, NSString *status_path, NSString *hash,
                                   uint32_t capacity, const RtkFlashProfile *marked,
                                   NSMutableDictionary *report) {
    NSDictionary *manifest = nil;
    for (NSString *suffix in @[@".json", @".flash.json"]) {
        NSString *path = [dump stringByAppendingString:suffix];
        if (![NSFileManager.defaultManager fileExistsAtPath:path]) continue;
        manifest = read_report(path);
        bool writer = [manifest[@"command"] isEqual:@"flash"];
        if ((!writer && ![manifest[@"command"] isEqual:@"dump"]) ||
            ![manifest[writer ? @"backup_verified" : @"dump_verified"] isEqual:@YES] ||
            ![manifest[writer ? @"backup_sha256" : @"sha256"] isEqual:hash] ||
            ![manifest[@"capacity_bytes"] isEqual:@(capacity)])
            @throw @"The adjacent backup report does not match the supplied dump.";
        break;
    }
    NSDictionary *metadata = status_path ? read_report(status_path) : manifest;
    if (status_path) {
        if (![metadata[@"command"] isEqual:@"status"] || ![metadata[@"success"] isEqual:@YES] ||
            ![metadata[@"capacity_bytes"] isEqual:@(capacity)])
            @throw @"Expected a successful status report of matching capacity.";
        report[@"status_identity_matched"] = @NO;
        if (manifest) {
            id md = manifest[@"display"], sd = metadata[@"display"];
            uint8_t edid_digest[32];
            if (![md isKindOfClass:NSDictionary.class] || ![sd isKindOfClass:NSDictionary.class] ||
                !read_hex(md[@"edid_sha256"], edid_digest, sizeof(edid_digest)) ||
                ![md[@"edid_sha256"] isEqual:sd[@"edid_sha256"]] ||
                ![manifest[@"jedec_id"] isEqual:metadata[@"jedec_id"]])
                @throw @"Status report identity differs from the verified dump report.";
            if ([manifest[@"sfdp_supported"] isEqual:@YES] &&
                (![metadata[@"sfdp_supported"] isEqual:@YES] ||
                 ![manifest[@"sfdp_header_hex"] isEqual:metadata[@"sfdp_header_hex"]] ||
                 ![manifest[@"sfdp_bfpt_hex"] isEqual:metadata[@"sfdp_bfpt_hex"]]))
                @throw @"Status report SFDP differs from the verified dump report.";
            report[@"status_identity_matched"] = @YES;
        }
    }
    uint8_t id_bytes[3];
    if (metadata && (!read_hex(metadata[@"jedec_id"], id_bytes, 3) ||
                     rtk_flash_classify(id_bytes, NULL) != capacity ||
                     (marked && memcmp(marked->jedec, id_bytes, 3))))
        @throw @"Reported JEDEC ID conflicts with the dump capacity or marked chip.";
    if ([metadata[@"sfdp_supported"] isEqual:@YES]) {
        uint8_t header[16], bfpt[64];
        RtkSfdpInfo sf;
        if (!read_hex(metadata[@"sfdp_header_hex"], header, sizeof(header)))
            @throw @"Invalid saved SFDP header.";
        size_t length = MIN((size_t)header[11] * 4u, sizeof(bfpt));
        if (!read_hex(metadata[@"sfdp_bfpt_hex"], bfpt, length) ||
            rtk_flash_parse_sfdp(header, bfpt, length, &sf) || !sf.supported ||
            (sf.density_bytes && sf.density_bytes != capacity))
            @throw @"Saved SFDP table is invalid or conflicts with the dump capacity.";
        uint32_t unit = rtk_sfdp_uniform_erase20(&sf, capacity);
        if (marked && !rtk_flash_marking_fits(marked, &sf, capacity))
            @throw @"Marked profile conflicts with the saved SFDP.";
        if (unit) {
            report[@"geometry_source"] = status_path ? @"status_report" : @"backup_report";
            return unit;
        }
    }
    if (marked) report[@"geometry_source"] = @"marking";
    return marked ? marked->erase_size : 0;
}

static uint32_t report_plan(NSMutableDictionary *report, NSData *current, NSData *target,
                            uint32_t unit) {
    uint32_t capacity = (uint32_t)current.length;
    uint32_t small = rtk_flash_count_changed_sectors(current.bytes, target.bytes, capacity);
    report[@"sectors_changed"] = @(small);
    report[@"sectors_total"] = @(capacity / RTK_FLASH_SECTOR_SIZE);
    if (unit) {
        NSMutableArray *offsets = [NSMutableArray new];
        const uint8_t *old = current.bytes, *next = target.bytes;
        for (uint32_t offset = 0; offset < capacity; offset += unit)
            if (memcmp(old + offset, next + offset, unit)) [offsets addObject:@(offset)];
        uint32_t count = (uint32_t)offsets.count;
        report[@"erase_unit_bytes"] = @(unit);
        report[@"erase_units_planned"] = @(count);
        report[@"erase_bytes_planned"] = @(count * unit);
        report[@"erase_offsets"] = offsets;
        printf("Planned erase: %u units of %u bytes, %u bytes total.\n", count, unit, count * unit);
    } else {
        uint32_t large = rtk_flash_count_units(current.bytes, target.bytes, capacity, RTK_FLASH_LARGE_SECTOR);
        report[@"erase_bytes_if_4k"] = @(small * RTK_FLASH_SECTOR_SIZE);
        if (capacity % RTK_FLASH_LARGE_SECTOR == 0) {
            report[@"erase_bytes_if_64k"] = @(large * RTK_FLASH_LARGE_SECTOR);
            printf("Erase geometry unknown: %u bytes with 4 KiB units, %u bytes with 64 KiB units.\n",
                   small * RTK_FLASH_SECTOR_SIZE, large * RTK_FLASH_LARGE_SECTOR);
        }
        if (!small) report[@"erase_bytes_planned"] = @0;
    }
    return small;
}

static void flash_progress_cb(void *ctx, uint32_t sector, uint32_t done, uint32_t total) {
    const RtkFlashProfile *profile = ctx;
    fprintf(stderr, "Verified erase unit at 0x%06X (%u / %u)\n", sector * profile->erase_size, done, total);
}

static void usage(FILE *out) {
    fputs("g32x-flash 0.1 — Kuycon G32X SPI NOR flasher (Apple Silicon, macOS 13+)\n"
          "\n"
          "  g32x-flash firmware.bin    back up, update and verify a G32X\n"
          "  g32x-flash list\n"
          "  g32x-flash status [--service 0xID] [--report status.json]\n"
          "  g32x-flash plan   fw.bin [--from-dump dump.bin | --service 0xID] [--report plan.json]\n"
          "  g32x-flash flash  fw.bin [--backup backup.bin] [--chip-model PART] [--confirm-flash]\n"
          "  g32x-flash recover [--service 0xID]\n"
          "\n"
          "Options:\n"
          "  --status-report file.json use a saved status with an offline dump\n"
          "  --chip-model PART         fallback for a chip with an independently known marking\n"
          "                            MX25L1605, MX25L1605D, W25Q16DV, W25Q16JV-IQ, GD25Q16C\n"
          "  --read-chunk 128          read block size (1..256, decimal)\n"
          "  --write-chunk 128         page program chunk (1..256, decimal)\n"
          "  --delay-us 200            delay before I2C transfer (0..100000)\n"
          "  --preserve-range OFF:LEN  preserve 4 KiB-aligned range from live flash (repeatable)\n"
          "  --overwrite-settings      do not preserve bank 1A (0x1A0000:0x10000)\n"
          "  --allow-missing-markers   allow an unmarked candidate in a plan only\n"
          "  --trace trace.jsonl       optional I2C trace log\n"
          "  --report file.json        JSON report output\n"
          "\n"
          "Writing requires confirmation in Terminal or --confirm-flash for unattended use.\n"
          "flash saves a verified full backup before unlocking or erasing.\n"
          "Changed physical erase units are reconstructed and the entire image is verified.\n", out);
}

static int g32x_flash_main(int argc, const char *argv[]) { @autoreleasepool {
    if (argc < 2 || !strcmp(argv[1], "--help") || !strcmp(argv[1], "help")) { usage(stdout); return 0; }
    if (!strcmp(argv[1], "--version")) { puts("g32x-flash 0.1"); return 0; }
    NSString *command = [NSString stringWithUTF8String:argv[1]];
    int first_option = 2;
    NSMutableDictionary<NSString *, NSString *> *options = [NSMutableDictionary new];
    if (command && ![command hasPrefix:@"-"] && [command.pathExtension.lowercaseString isEqualToString:@"bin"]) {
        options[@"--image"] = command;
        command = @"flash";
    } else if (([command isEqualToString:@"flash"] || [command isEqualToString:@"plan"]) &&
               argc > 2 && argv[2][0] != '-') {
        NSString *image = [NSString stringWithUTF8String:argv[2]];
        if (!image.length) { usage(stderr); return 2; }
        options[@"--image"] = image;
        first_option = 3;
    }
    if (!command || ![@[@"list", @"status", @"plan", @"flash", @"recover"] containsObject:command]) {
        usage(stderr); return 2;
    }

    RtkFlashRange custom_ranges[MAX_PRESERVE_RANGES];
    size_t custom_range_count = 0;
    bool confirm_flash = false;
    bool overwrite_settings = false;
    bool allow_missing_markers = false;

    for (int i = first_option; i < argc; ++i) {
        NSString *key = [NSString stringWithUTF8String:argv[i]];
        if (!key) { fprintf(stderr, "Invalid argument.\n"); return 2; }
        if ([key isEqualToString:@"--confirm-flash"]) {
            if (confirm_flash) { fprintf(stderr, "Duplicate --confirm-flash\n"); return 2; }
            confirm_flash = true; continue;
        }
        if ([key isEqualToString:@"--overwrite-settings"]) {
            if (overwrite_settings) { fprintf(stderr, "Duplicate --overwrite-settings\n"); return 2; }
            overwrite_settings = true; continue;
        }
        if ([key isEqualToString:@"--allow-missing-markers"]) {
            if (allow_missing_markers) { fprintf(stderr, "Duplicate --allow-missing-markers\n"); return 2; }
            allow_missing_markers = true; continue;
        }
        if ([key isEqualToString:@"--preserve-range"]) {
            if (i + 1 >= argc || custom_range_count >= MAX_PRESERVE_RANGES) {
                fprintf(stderr, "Invalid or too many --preserve-range options.\n"); return 2;
            }
            NSString *val = [NSString stringWithUTF8String:argv[++i]];
            if (!val || !parse_range(val.UTF8String, &custom_ranges[custom_range_count])) {
                fprintf(stderr, "Invalid --preserve-range value.\n"); return 2;
            }
            ++custom_range_count;
            continue;
        }
        if (![@[@"--service", @"--image", @"--backup", @"--from-dump", @"--report",
                @"--read-chunk", @"--write-chunk", @"--delay-us", @"--trace", @"--chip-model", @"--status-report"] containsObject:key] ||
            i + 1 >= argc || options[key]) {
            fprintf(stderr, "Invalid or duplicate option: %s\n", argv[i]); return 2;
        }
        NSString *val = [NSString stringWithUTF8String:argv[++i]];
        if (!val || val.length == 0) {
            fprintf(stderr, "Invalid value for %s\n", key.UTF8String); return 2;
        }
        options[key] = val;
    }

    bool is_list = [command isEqualToString:@"list"];
    bool is_status = [command isEqualToString:@"status"];
    bool is_plan = [command isEqualToString:@"plan"];
    bool is_flash = [command isEqualToString:@"flash"];
    bool is_recover = [command isEqualToString:@"recover"];

    NSString *model = options[@"--chip-model"];
    const RtkFlashProfile *profile = model ? rtk_flash_profile(model.UTF8String) : NULL;
    if ((model && (!profile || is_list || is_recover)) || (is_flash && allow_missing_markers)) {
        fprintf(stderr, "Invalid chip marking or firmware options. See --help.\n");
        return 2;
    }
    if (is_list && (options[@"--service"] || options[@"--image"] || options[@"--backup"] ||
                    options[@"--from-dump"] || options[@"--read-chunk"] || options[@"--write-chunk"] ||
                    options[@"--delay-us"] || options[@"--trace"] || confirm_flash ||
                    overwrite_settings || allow_missing_markers || custom_range_count)) {
        usage(stderr); return 2;
    }
    if ((is_status || is_recover) &&
        (options[@"--image"] || options[@"--backup"] || options[@"--from-dump"] ||
         options[@"--read-chunk"] || options[@"--write-chunk"] || confirm_flash ||
         overwrite_settings || allow_missing_markers || custom_range_count)) {
        usage(stderr); return 2;
    }
    if (is_plan && (!options[@"--image"] || options[@"--backup"] || options[@"--write-chunk"] ||
                    confirm_flash || (options[@"--from-dump"] && options[@"--service"]))) {
        usage(stderr); return 2;
    }
    if (options[@"--status-report"] && !(is_plan && options[@"--from-dump"])) { usage(stderr); return 2; }
    if (is_flash && (!options[@"--image"] || (!confirm_flash && !isatty(STDIN_FILENO)) ||
                     options[@"--from-dump"])) {
        fprintf(stderr, "Select a firmware image and confirm in Terminal or pass --confirm-flash.\n");
        usage(stderr); return 2;
    }

    size_t read_chunk = 128, write_chunk = 128;
    useconds_t delay = 200;
    uint64_t service_filter = 0;
    if (options[@"--read-chunk"]) {
        unsigned long long v = 0;
        if (!parse_u64(options[@"--read-chunk"].UTF8String, false, &v) || v < 1 || v > RTK_FLASH_MAX_CHUNK) {
            fprintf(stderr, "Invalid --read-chunk\n"); return 2;
        }
        read_chunk = (size_t)v;
    }
    if (options[@"--write-chunk"]) {
        unsigned long long v = 0;
        if (!parse_u64(options[@"--write-chunk"].UTF8String, false, &v) || v < 1 || v > RTK_FLASH_PAGE_SIZE) {
            fprintf(stderr, "Invalid --write-chunk\n"); return 2;
        }
        write_chunk = (size_t)v;
    }
    if (options[@"--delay-us"]) {
        unsigned long long v = 0;
        if (!parse_u64(options[@"--delay-us"].UTF8String, false, &v) || v > 100000) {
            fprintf(stderr, "Invalid --delay-us\n"); return 2;
        }
        delay = (useconds_t)v;
    }
    if (options[@"--service"]) {
        unsigned long long v = 0;
        if (!parse_u64(options[@"--service"].UTF8String, true, &v) || v == 0) {
            fprintf(stderr, "Invalid --service\n"); return 2;
        }
        service_filter = (uint64_t)v;
    }

    for (NSString *key in @[@"--image", @"--backup", @"--from-dump", @"--report", @"--trace", @"--status-report"]) {
        if (options[key] && !valid_file_arg(options[key])) {
            fprintf(stderr, "Invalid file path for %s\n", key.UTF8String); return 2;
        }
    }

    NSString *image_path = options[@"--image"];
    NSString *backup_path = options[@"--backup"] ?: (is_flash ? default_backup_path() : nil);
    NSString *backup_partial = backup_path ? [backup_path stringByAppendingString:@".partial"] : nil;
    NSString *from_dump_path = options[@"--from-dump"];
    NSString *report_path = options[@"--report"];
    if (is_flash && !report_path) report_path = [backup_path stringByAppendingString:@".flash.json"];
    NSString *trace_path = options[@"--trace"];

    /* Ensure all output files are distinct (and never alias input image). */
    NSMutableSet<NSArray *> *used_paths = [NSMutableSet new];
    for (NSString *p in @[image_path ?: @"", from_dump_path ?: @"",
                          backup_path ?: @"", backup_partial ?: @"",
                          report_path ?: @"", trace_path ?: @"", options[@"--status-report"] ?: @""]) {
        if (p.length == 0) continue;
        NSArray *k = output_path_key(p);
        if (!k) {
            fprintf(stderr, "Could not inspect directory for %s: %s\n", p.fileSystemRepresentation, strerror(errno));
            return 6;
        }
        if ([used_paths containsObject:k]) {
            fprintf(stderr, "File paths must be distinct: %s\n", p.fileSystemRepresentation); return 2;
        }
        [used_paths addObject:k];
    }

    if (from_dump_path) {
        for (NSString *suffix in @[@".json", @".flash.json"]) {
            NSArray *key = output_path_key([from_dump_path stringByAppendingString:suffix]);
            if (key && [used_paths containsObject:key]) {
                fprintf(stderr, "Keep the backup sidecar path for the backup report.\n");
                return 2;
            }
        }
    }

    /* Validate firmware image before touching any hardware or creating backup files. */
    NSData *fw_image = nil;
    if (image_path) {
        struct stat st;
        if (stat(image_path.fileSystemRepresentation, &st) != 0 || !S_ISREG(st.st_mode)) {
            fprintf(stderr, "Cannot read regular firmware file %s\n", image_path.fileSystemRepresentation);
            return 6;
        }
        if (st.st_size < 0x200000 || st.st_size > RTK_FLASH_MAX_CAPACITY) {
            fprintf(stderr, "Unsupported firmware file size.\n"); return 2;
        }
        fw_image = [NSData dataWithContentsOfFile:image_path];
        if (!fw_image || fw_image.length == 0 ||
            fw_image.length > RTK_FLASH_MAX_CAPACITY ||
            (fw_image.length & (RTK_FLASH_SECTOR_SIZE - 1u)) != 0 ||
            fw_image.length < 0x200000) {
            fprintf(stderr, "Invalid firmware image size (%zu bytes; expected >= 2 MiB, 4 KiB-aligned).\n",
                    fw_image ? fw_image.length : 0);
            return 2;
        }
        bool markers = g32x_markers(fw_image);
        if (!markers && !allow_missing_markers) {
            fprintf(stderr, "Missing G32X firmware markers. Check the image model and panel.\n");
            return 2;
        }
    }

    /* Assemble preserve ranges (default: bank 1A user settings). */
    RtkFlashRange preserves[MAX_PRESERVE_RANGES + 1];
    size_t preserve_count = 0;
    if (!overwrite_settings && (is_plan || is_flash)) {
        preserves[preserve_count++] = (RtkFlashRange){G32X_SETTINGS_BANK_OFFSET, G32X_SETTINGS_BANK_LENGTH};
    }
    for (size_t i = 0; i < custom_range_count; ++i) preserves[preserve_count++] = custom_ranges[i];

    int report_fd = -1, backup_fd = -1, lock_fd = -1;
    IOPMAssertionID display_awake = kIOPMNullAssertionID;
    IOPMAssertionID system_awake = kIOPMNullAssertionID;
    FILE *trace = NULL;
    NSArray<NSString *> *guards = nil;
    NSMutableArray<NSString *> *owned_guards = [NSMutableArray new];
    if (report_path && (report_fd = reserve_file(report_path)) < 0) {
        fprintf(stderr, "Could not create report %s: %s\n", report_path.fileSystemRepresentation, strerror(errno));
        return 6;
    }

    NSMutableDictionary *report = [@{@"tool_version": @"0.1", @"command": command,
                                    @"started_utc": utc_now(), @"i2c_address_7bit": @74,
                                    @"success": @NO} mutableCopy];
    if (is_flash) fprintf(stderr, "Backup: %s\nReport: %s\n", backup_path.fileSystemRepresentation, report_path.fileSystemRepresentation);
    if (model) report[@"marked_chip_model"] = model;
    if (fw_image) {
        report[@"image_file"] = image_path;
        report[@"image_bytes"] = @(fw_image.length);
        report[@"image_sha256"] = sha_data(fw_image);
        report[@"image_sum16"] = [NSString stringWithFormat:@"0x%04x", sum16_data(fw_image)];
    }

    Native native = {.registry_lock_fd = -1, .delay_us = delay};
    RtkFlashSession session;
    rtk_flash_init(&session, (RtkFlashIO){
        .context = &native, .read = native_read, .write = native_write,
        .write_bytes = native_write_bytes, .now_ms = milliseconds,
        .sleep_ms = sleep_ms, .cancelled = was_cancelled});

    int exit_code = 3;
    @try {
        if (is_plan && from_dump_path) {
            /* 100% offline planning against an existing dump file (no IOKit needed). */
            struct stat st;
            if (stat(from_dump_path.fileSystemRepresentation, &st) || !S_ISREG(st.st_mode) ||
                st.st_size != (off_t)fw_image.length) {
                exit_code = 6; @throw @"Expected a regular dump matching the image size.";
            }
            if (profile && fw_image.length != (UINT32_C(1) << profile->jedec[2])) {
                exit_code = 2; @throw @"Image size conflicts with the marked chip model.";
            }
            NSData *cur = [NSData dataWithContentsOfFile:from_dump_path];
            if (!cur || cur.length != fw_image.length) {
                exit_code = 6; @throw @"Offline dump file could not be read or size differs from image.";
            }
            NSMutableData *merged = [fw_image mutableCopy];
            if (rtk_flash_apply_preserves(merged.mutableBytes, cur.bytes, (uint32_t)cur.length,
                                          preserves, preserve_count)) {
                exit_code = 2; @throw @"Preserve range out of bounds for image size.";
            }
            NSString *current_hash = sha_data(cur);
            exit_code = 2;
            uint32_t unit = offline_erase_unit(from_dump_path, options[@"--status-report"], current_hash,
                                               (uint32_t)cur.length, profile, report);
            uint32_t changed = report_plan(report, cur, merged, unit);
            report[@"offline_plan"] = @YES;
            report[@"current_sha256"] = current_hash;
            report[@"merged_sha256"] = sha_data(merged);
            report[@"flash_modified"] = @NO;
            printf("Offline plan: %u / %u sectors differ; merged SHA-256: %s\n",
                   changed, (uint32_t)(cur.length / RTK_FLASH_SECTOR_SIZE),
                   sha_data(merged).UTF8String);
            exit_code = 0;
        } else {
            if (!load_api()) @throw @"IOAVService API unavailable. This version requires Apple Silicon.";
            NSArray *inventory = displays();
            report[@"displays"] = inventory;
            if (is_list) {
                NSData *json = [NSJSONSerialization dataWithJSONObject:inventory
                                options:NSJSONWritingPrettyPrinted | NSJSONWritingSortedKeys error:NULL];
                fwrite(json.bytes, 1, json.length, stdout); puts("");
                exit_code = 0;
            } else {
                NSMutableArray *matches = [NSMutableArray new];
                for (NSDictionary *d in inventory) {
                    if (![d[@"edid_valid"] boolValue] || ![d[@"ioav_openable"] boolValue] ||
                        ![d[@"name"] localizedCaseInsensitiveContainsString:@"G32X"] ||
                        ![d[@"manufacturer"] isEqualToString:@"KUY"]) continue;
                    if (service_filter && [d[@"registry_id"] unsignedLongLongValue] != service_filter) continue;
                    [matches addObject:d];
                }
                if (matches.count != 1)
                    @throw @"Could not select a unique Kuycon G32X. Run list and specify --service if needed.";
                NSDictionary *target = matches[0];
                report[@"display"] = target;
                NSString *lock_key = target[@"registry_path"] ?: target[@"edid_sha256"];
                NSString *lock_hash = sha_data([lock_key dataUsingEncoding:NSUTF8StringEncoding]);
                lock_fd = acquire_display_lock([lock_hash substringToIndex:16]);
                if (lock_fd < 0) @throw @"Another instance is using this display or the lock is unavailable.";
                if (is_flash && !target[@"registry_path"]) @throw @"A stable connector path is required for flashing.";
                guards = pending_paths(target, lock_hash);
                if (display_has_pending_image(guards))
                    @throw @"An unfinished update requires verified service recovery. See its backup and report.";
                if (is_flash && !confirm_flash) {
                    fprintf(stderr, "Back up and update %s (%s) from %s? [y/N] ",
                            [target[@"name"] UTF8String], [target[@"service_id"] UTF8String],
                            image_path.fileSystemRepresentation);
                    fflush(stderr);
                    char reply[16];
                    if (!fgets(reply, sizeof(reply), stdin) ||
                        (strcasecmp(reply, "y\n") && strcasecmp(reply, "yes\n"))) {
                        exit_code = 130; @throw @"Update cancelled before ISP entry.";
                    }
                }
                if (!open_locked_display(&native, target))
                    @throw @"Could not lock the display service or verify its EDID.";
                native.identity = (CFDictionaryRef)CFRetain((__bridge CFDictionaryRef)target);

                if (trace_path) {
                    int fd = reserve_file(trace_path);
                    if (fd < 0) { exit_code = 6; @throw @"Could not create trace file."; }
                    trace = fdopen(fd, "w");
                    if (!trace) { close(fd); exit_code = 6; @throw @"Could not open trace file."; }
                    native.trace = trace;
                }
                if (is_flash) {
                    struct stat info;
                    if (lstat(backup_path.fileSystemRepresentation, &info) == 0 || errno != ENOENT) {
                        exit_code = 6; @throw @"Backup file already exists or path is inaccessible.";
                    }
                    backup_fd = reserve_file(backup_partial);
                    if (backup_fd < 0) { exit_code = 6; @throw @"Could not create backup .partial file."; }
                    report[@"backup_file"] = backup_path;
                }
                if (pm_create_assertion(kIOPMAssertionTypePreventUserIdleDisplaySleep,
                            kIOPMAssertionLevelOn, CFSTR("G32X ISP flash"), &display_awake) ||
                    pm_create_assertion(kIOPMAssertionTypePreventUserIdleSystemSleep,
                            kIOPMAssertionLevelOn, CFSTR("G32X ISP flash"), &system_awake))
                    @throw @"Could not prevent automatic sleep; ISP was not entered.";
                report[@"idle_sleep_prevented_during_session"] = @YES;
#ifdef G32X_TESTING
                if (!test_skip_sigaction) {
#endif
                struct sigaction action = {0}; action.sa_handler = stop_signal;
                sigemptyset(&action.sa_mask);
                sigaction(SIGINT, &action, NULL); sigaction(SIGTERM, &action, NULL); sigaction(SIGHUP, &action, NULL);
#ifdef G32X_TESTING
                }
#endif
                if (is_recover) {
                    if (rtk_flash_recover(&session)) {
                        if (session.reset_attempted) exit_code = 7;
                        @throw [NSString stringWithUTF8String:session.error];
                    }
                    puts("Controller restarted; ISP bit cleared.");
                    exit_code = 0;
                } else {
                    exit_code = 4;
                    if (rtk_flash_enter(&session)) @throw [NSString stringWithUTF8String:session.error];
                    RtkFlashChip chip;
                    if (rtk_flash_identify(&session, &chip)) @throw [NSString stringWithUTF8String:session.error];
                    report[@"jedec_id"] = hex_data(chip.jedec, 3);
                    report[@"capacity_bytes"] = @(chip.capacity);
                    if (chip.family) report[@"flash_family"] = [NSString stringWithUTF8String:chip.family];
                    if (chip.kind == RTK_CHIP_UNKNOWN || chip.capacity == 0)
                        @throw @"Unrecognized flash chip; aborting before status/write operations.";

                    RtkFlashProbeInfo probe;
                    if (rtk_flash_read_probe_info(&session, &probe)) @throw [NSString stringWithUTF8String:session.error];
                    report_sfdp(report, &probe.sfdp);
                    report[@"rems_id"] = hex_data(probe.rems, 2);
                    report[@"res_id"] = [NSString stringWithFormat:@"%02x", probe.res];
                    if (probe.has_scur) report[@"scur"] = @(probe.scur);
                    if (rtk_flash_resolve_profile(&session, &probe, profile)) @throw [NSString stringWithUTF8String:session.error];
                    profile = session.chip.profile;
                    uint32_t unit = profile ? profile->erase_size : rtk_sfdp_uniform_erase20(&probe.sfdp, chip.capacity);
                    if (unit) {
                        report[@"erase_unit_bytes"] = @(unit);
                        report[@"geometry_source"] = model ? @"marking" : @"live_sfdp";
                    }
                    if (profile) {
                        report[@"write_profile"] = [NSString stringWithUTF8String:profile->model];
                        report[@"profile_source"] = model ? @"marking" : @"live_sfdp";
                    }
                    RtkFlashStatus st;
                    if (rtk_flash_read_status(&session, &st)) @throw [NSString stringWithUTF8String:session.error];
                    report[@"status_sr1"] = @(st.sr1);
                    if (st.has_sr2) report[@"status_sr2"] = @(st.sr2);
                    if (st.has_sr3) {
                        report[@"status_sr3"] = @(st.sr3);
                        report[@"wps_individual_locks"] = @(st.wps_individual_locks);
                    }

                    if (is_status) {
                        printf("JEDEC: %02X %02X %02X (%s, %u bytes), REMS=%02X %02X, RES=%02X, SR1=%02X",
                               chip.jedec[0], chip.jedec[1], chip.jedec[2], chip.family, chip.capacity,
                               probe.rems[0], probe.rems[1], probe.res, st.sr1);
                        if (probe.has_scur) printf(", SCUR=%02X", probe.scur);
                        if (probe.sfdp.supported) {
                            printf(", SFDP=%u.%u (density=%u, 4KiB_0x20=%s, tables=%zu)\n",
                                   probe.sfdp.major_rev, probe.sfdp.minor_rev,
                                   probe.sfdp.density_bytes,
                                   probe.sfdp.erase_4k_20_confirmed ? "yes" : "no",
                                   probe.sfdp.table_count);
                            for (size_t i = 1; i < probe.sfdp.table_count; ++i) {
                                const RtkSfdpTable *t = &probe.sfdp.tables[i];
                                printf("SFDP table[%zu]: id=0x%02X rev=%u.%u offset=0x%06X dwords=%u data=%s\n",
                                       i, t->id_lsb, t->major_rev, t->minor_rev, t->offset, t->dwords,
                                       hex_data(t->raw_data, t->raw_data_len).UTF8String);
                            }
                        } else {
                            puts(", SFDP=none");
                        }
                        exit_code = 0;
                    } else {
                        if (fw_image.length != chip.capacity)
                            @throw @"Firmware image size does not match physical flash chip capacity.";
                        exit_code = 5;

                        /* Sanity-check single-byte vs block read before reading full flash. */
                        uint8_t s1[256], s2[256];
                        MemSink ms1 = {s1, 256, 0}, ms2 = {s2, 256, 0};
                        if (rtk_flash_read_region(&session, 0, 256, 1, mem_sink, &ms1) ||
                            rtk_flash_read_region(&session, 0, 256, read_chunk, mem_sink, &ms2))
                            @throw [NSString stringWithUTF8String:session.error];
                        if (ms1.done != 256 || ms2.done != 256 || memcmp(s1, s2, 256) != 0)
                            @throw @"Byte and block reads differ on first 256 bytes; aborting.";

                        if (!varied_sample(s1, sizeof(s1)))
                            @throw @"Uniform flash sample. Cannot verify the backup read path.";
                        /* Read full current flash (and verify with second pass before flashing). */
                        NSMutableData *current = [NSMutableData dataWithLength:chip.capacity];
                        if (!current) { exit_code = 6; @throw @"Out of memory allocating flash buffer."; }
                        MemSink cur_sink = {current.mutableBytes, chip.capacity, 0};
                        if (rtk_flash_read_region(&session, 0, chip.capacity, read_chunk, mem_sink, &cur_sink))
                            @throw [NSString stringWithUTF8String:session.error];
                        if (!g32x_markers(current))
                            @throw @"Current flash lacks the G32X firmware markers. Aborting before backup publication.";
                        NSString *cur_sha = sha_data(current);
                        report[@"current_sha256"] = cur_sha;

                        if (is_flash) {
                            /* Double-read verify current flash and save verified backup BEFORE any write! */
                            NSMutableData *verify_cur = [NSMutableData dataWithLength:chip.capacity];
                            if (!verify_cur) { exit_code = 6; @throw @"Out of memory allocating verify buffer."; }
                            MemSink ver_sink = {verify_cur.mutableBytes, chip.capacity, 0};
                            if (rtk_flash_read_region(&session, 0, chip.capacity, read_chunk, mem_sink, &ver_sink))
                                @throw [NSString stringWithUTF8String:session.error];
                            if (memcmp(current.bytes, verify_cur.bytes, chip.capacity) != 0)
                                @throw @"Two pre-flash reads of current flash differ; aborting before any write.";
                            if (write_all(backup_fd, current.bytes, current.length) || fsync(backup_fd) ||
                                publish_file(backup_partial, backup_path, report)) {
                                exit_code = 6; @throw @"Could not save verified pre-flash backup; aborting before any write.";
                            }
                            NSData *on_disk = [NSData dataWithContentsOfFile:backup_path];
                            if (![current isEqualToData:on_disk]) {
                                exit_code = 6; @throw @"Published backup differs from the verified flash reads.";
                            }
                            printf("Verified backup saved: %s\n", backup_path.fileSystemRepresentation);
                            report[@"backup_verified"] = @YES;
                            report[@"backup_sha256"] = cur_sha;
                        }

                        NSMutableData *merged = [fw_image mutableCopy];
                        if (rtk_flash_apply_preserves(merged.mutableBytes, current.bytes, chip.capacity,
                                                      preserves, preserve_count)) {
                            exit_code = 2; @throw @"Preserve range out of bounds for flash capacity.";
                        }
                        NSString *merged_sha = sha_data(merged);
                        uint32_t changed = report_plan(report, current, merged, unit);
                        report[@"merged_sha256"] = merged_sha;

                        if (is_plan) {
                            report[@"flash_modified"] = @NO;
                            printf("Live plan: %u / %u sectors differ; merged SHA-256: %s\n",
                                   changed, chip.capacity / RTK_FLASH_SECTOR_SIZE, merged_sha.UTF8String);
                            exit_code = 0;
                        } else if (changed == 0) {
                            report[@"flash_modified"] = @NO;
                            report[@"final_verify_matched"] = @YES;
                            puts("Flash already matches target image; 0 sectors modified.");
                            exit_code = 0;
                        } else {
                            if (!profile) {
                                exit_code = 4;
                                @throw @"Write protocol could not be identified automatically. The verified backup is saved. Supply a supported --chip-model only if its marking is known.";
                            }
                            /* Re-read the live identity after the two full backup passes. */
                            RtkFlashChip fresh;
                            RtkFlashProbeInfo fresh_probe;
                            if (rtk_flash_identify(&session, &fresh) || memcmp(fresh.jedec, chip.jedec, 3) ||
                                rtk_flash_read_probe_info(&session, &fresh_probe) ||
                                rtk_flash_resolve_profile(&session, &fresh_probe, model ? profile : NULL) ||
                                session.chip.profile != profile) {
                                exit_code = 4; @throw @"Could not reconfirm the live write profile after backup.";
                            }
                            /* Perform guarded unlock -> diff erase/program/verify -> full verify -> protect. */
                            NSData *record = [NSJSONSerialization dataWithJSONObject:
                                @{@"backup_sha256": cur_sha, @"target_sha256": merged_sha, @"model": report[@"write_profile"]}
                                options:0 error:NULL];
                            for (NSString *path in guards) {
                                int fd = reserve_file(path);
                                if (fd < 0) { exit_code = 6; @throw @"Could not reserve the pending-update guard."; }
                                [owned_guards addObject:path];
                                bool saved = record && !write_all(fd, record.bytes, record.length) && !fsync(fd);
                                close(fd);
                                if (!saved) { exit_code = 6; @throw @"Could not persist the pending-update guard."; }
                            }
                            rtk_flash_allow_writes(&session, true);
                            if (rtk_flash_unprotect(&session))
                                @throw [NSString stringWithUTF8String:session.error];

                            RtkFlashStats stats = {0};
                            int wrc = rtk_flash_write_diff(&session, current.bytes, merged.bytes,
                                                           chip.capacity, read_chunk, write_chunk,
                                                           &stats, flash_progress_cb, (void *)profile);
                            report[@"flash_modified"] = @(session.image_unverified || stats.sectors_erased != 0);
                            report[@"sectors_erased"] = @(stats.sectors_erased);
                            report[@"sectors_programmed"] = @(stats.sectors_programmed);
                            report[@"sectors_verified"] = @(stats.sectors_verified);
                            report[@"pages_programmed"] = @(stats.pages_programmed);
                            report[@"pages_skipped_ff"] = @(stats.pages_skipped_ff);
                            if (wrc) {
                                NSString *cause = [NSString stringWithUTF8String:session.error];
                                if (session.image_unverified) {
                                    report[@"rollback_attempted"] = @YES;
                                    int rc = rtk_flash_rollback(&session, current.bytes, chip.capacity,
                                                                read_chunk, write_chunk);
                                    report[@"backup_restored_verified"] = @(rc == 0);
                                    if (rc) report[@"rollback_error"] = [NSString stringWithUTF8String:session.error];
                                }
                                @throw cause;
                            }
                            /* write_diff compared every byte of the full readback to merged. */
                            report[@"final_readback_sha256"] = merged_sha;
                            report[@"final_verify_matched"] = @YES;

                            if (rtk_flash_protect(&session))
                                @throw [NSString stringWithUTF8String:session.error];
                            report[@"protection_restored"] = @YES;
                            printf("Flash complete and verified (%u sectors updated).\nSHA-256: %s\n",
                                   stats.sectors_verified, merged_sha.UTF8String);
                            exit_code = 0;
                        }
                    }
                }
            }
        }
    } @catch (id reason) {
        NSString *text = [reason isKindOfClass:[NSString class]] ? reason : [reason description];
        report[@"error"] = text;
        fprintf(stderr, "Error: %s\n", text.UTF8String);
    } @finally {
        bool interrupted_before_cleanup = (interrupted != 0);
        if (session.entry_attempted && (!session.reset_confirmed || session.protection_pending)) {
            fprintf(stderr, "Finishing ISP session…\n");
            if (rtk_flash_finish(&session)) {
                report[@"cleanup_error"] = [NSString stringWithUTF8String:session.cleanup_error];
                fprintf(stderr, "%s\n", session.cleanup_error);
                exit_code = 7;
            } else {
                fprintf(stderr, "Normal mode confirmed.\n");
            }
        }
        report[@"entry_attempted"] = @(session.entry_attempted);
        report[@"reset_attempted"] = @(session.reset_attempted);
        report[@"reset_confirmed"] = @(session.reset_confirmed);
        report[@"protection_restored"] = @(session.protection_restored);
        report[@"image_unverified"] = @(session.image_unverified);
        if (!session.image_unverified && !session.protection_pending) {
            for (NSString *guard in [owned_guards copy]) {
                if (unlink(guard.fileSystemRepresentation)) {
                    report[@"guard_error"] = @"Could not remove the completed update guard.";
                    if (!exit_code) exit_code = 6;
                } else [owned_guards removeObject:guard];
            }
        }
        if (owned_guards.count) report[@"recovery_guards"] = owned_guards;
        report[@"i2c_reads"] = @(native.reads);
        report[@"i2c_writes"] = @(native.writes);
        report[@"i2c_bytes_read"] = @(native.read_bytes);
        report[@"i2c_bytes_written"] = @(native.written_bytes);
        report[@"service_reopens_after_reset"] = @(native.service_reopens);
        if (native.last_error[0]) report[@"last_transport_error"] = [NSString stringWithUTF8String:native.last_error];
        if (backup_fd >= 0) { fsync(backup_fd); close(backup_fd); }
        if (trace) fclose(trace);
        if (native.service) CFRelease(native.service);
        if (native.identity) CFRelease(native.identity);
        if (native.registry_lock_fd >= 0) { close(native.legacy_lock_fd); close(native.registry_lock_fd); }
        if (lock_fd >= 0) close(lock_fd);
        if (display_awake != kIOPMNullAssertionID) pm_release_assertion(display_awake);
        if (system_awake != kIOPMNullAssertionID) pm_release_assertion(system_awake);
        if (interrupted_before_cleanup) {
            if (exit_code != 0 && exit_code != 7) exit_code = 130;
            else if (exit_code == 0) report[@"interrupted_during_cleanup"] = @YES;
        } else if (interrupted) {
            report[@"interrupted_during_cleanup"] = @YES;
        }
        report[@"success"] = (exit_code == 0 ? @YES : @NO);
        report[@"exit_code"] = @(exit_code);
        report[@"finished_utc"] = utc_now();
        if (report_fd >= 0) {
            NSError *error = nil;
            NSData *json = [NSJSONSerialization dataWithJSONObject:report
                            options:NSJSONWritingPrettyPrinted | NSJSONWritingSortedKeys error:&error];
            if (!json || write_all(report_fd, json.bytes, json.length) ||
                write_all(report_fd, "\n", 1) || fsync(report_fd)) {
                fprintf(stderr, "Could not finalize JSON report.\n");
                if (!exit_code) exit_code = 6;
            }
            close(report_fd);
        }
    }
    return exit_code;
}}

#ifndef G32X_TESTING
int main(int argc, const char *argv[]) { return g32x_flash_main(argc, argv); }
#endif
