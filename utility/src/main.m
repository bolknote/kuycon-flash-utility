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
#include "rtk_read.h"

typedef CFTypeRef (*AVCreate)(CFAllocatorRef, io_service_t);
typedef IOReturn (*AVEdid)(CFTypeRef, CFDataRef *);
typedef IOReturn (*AVRead)(CFTypeRef, uint32_t, uint32_t, void *, uint32_t);
typedef IOReturn (*AVWrite)(CFTypeRef, uint32_t, uint32_t, void *, uint32_t);
static AVCreate av_create;
static AVEdid av_edid;
static AVRead av_read;
static AVWrite av_write;
static volatile sig_atomic_t interrupted;

static void stop_signal(int sig) { (void)sig; interrupted = 1; }
static uint64_t milliseconds(void *context) {
    (void)context;
    struct timespec t;
    clock_gettime(CLOCK_MONOTONIC, &t);
    return (uint64_t)t.tv_sec * 1000u + (uint64_t)t.tv_nsec / 1000000u;
}
static void sleep_ms(void *context, unsigned ms) {
    (void)context;
    struct timespec t = {.tv_sec = ms / 1000, .tv_nsec = (long)(ms % 1000) * 1000000};
    while (nanosleep(&t, &t) && errno == EINTR) {}
}
static bool was_cancelled(void *context) { (void)context; return interrupted != 0; }

static NSString *hex_data(const void *bytes, size_t count) {
    const uint8_t *p = bytes;
    NSMutableString *s = [NSMutableString stringWithCapacity:count * 2];
    for (size_t i = 0; i < count; ++i) [s appendFormat:@"%02x", p[i]];
    return s;
}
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

static bool load_api(void) {
    void *handle = dlopen("/System/Library/Frameworks/IOKit.framework/IOKit", RTLD_NOW | RTLD_LOCAL);
    if (!handle) return false;
    av_create = (AVCreate)dlsym(handle, "IOAVServiceCreateWithService");
    av_edid = (AVEdid)dlsym(handle, "IOAVServiceCopyEDID");
    av_read = (AVRead)dlsym(handle, "IOAVServiceReadI2C");
    av_write = (AVWrite)dlsym(handle, "IOAVServiceWriteI2C");
    return av_create && av_edid && av_read && av_write;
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
            if (!p[off] && !p[off+1] && !p[off+2] && p[off+3] == 0xfc) {
                NSString *name = [[NSString alloc] initWithBytes:p+off+5 length:13 encoding:NSASCIIStringEncoding];
                if (name) d[@"name"] = [name stringByTrimmingCharactersInSet:
                                        [NSCharacterSet whitespaceAndNewlineCharacterSet]];
            }
        }
    }
    return d;
}

static NSArray<NSDictionary *> *displays(void) {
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
            IORegistryEntryGetRegistryEntryID(object, &rid);
            CFTypeRef av = av_create(kCFAllocatorDefault, object);
            CFDataRef edid = NULL;
            IOReturn status = av ? av_edid(av, &edid) : kIOReturnNotOpen;
            NSMutableDictionary *info = [@{@"service_id": [NSString stringWithFormat:@"0x%llx", (unsigned long long)rid],
                                            @"registry_id": @(rid), @"ioav_openable": @(av != NULL),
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
        IOObjectRelease(object);
    }
    IOObjectRelease(iterator);
    return result;
}

static CFTypeRef open_display(NSDictionary *display) {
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
    bool matches = !status && edid &&
        [sha_data((__bridge NSData *)edid) isEqualToString:display[@"edid_sha256"]];
    if (edid) CFRelease(edid);
    if (!matches) { CFRelease(av); return NULL; }
    return av;
}

typedef struct {
    CFTypeRef service;
    __unsafe_unretained NSDictionary *identity;
    useconds_t delay_us;
    FILE *trace;
    uint64_t reads, writes, read_bytes;
    unsigned service_reopens;
    bool reset_started;
    char last_error[256];
} Native;

static bool reconnect_after_reset(Native *n) {
    NSString *path = n->identity[@"registry_path"];
    NSString *hash = n->identity[@"edid_sha256"];
    if (!path || !hash) return false;
    NSMutableArray *matches = [NSMutableArray new];
    for (NSDictionary *candidate in displays()) {
        if ([candidate[@"registry_path"] isEqualToString:path] &&
            [candidate[@"edid_sha256"] isEqualToString:hash]) [matches addObject:candidate];
    }
    if (matches.count != 1) return false;
    CFTypeRef replacement = open_display(matches[0]);
    if (!replacement) return false;
    CFRelease(n->service);
    n->service = replacement;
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
    if (n->delay_us) usleep(n->delay_us);
    memset(data, 0xa5, length);
    IOReturn r = av_read(n->service, RTK_ISP_ADDRESS, reg, data, (uint32_t)length);
    ++n->reads;
    /* EE reset invalidates the Mach port on this G32X/macOS combination. Only
     * recovery status reads may reconnect, and only to the exact same connector
     * path AND EDID. Never retry a FIFO read with an uncertain cursor. */
    if (r && reg == 0x6f && n->reset_started && reconnect_after_reset(n)) {
        r = av_read(n->service, RTK_ISP_ADDRESS, reg, data, (uint32_t)length);
        ++n->reads;
    }
    if (!r) n->read_bytes += length;
    trace_io(n, "read", reg, data, length, r);
    if (r) snprintf(n->last_error, sizeof(n->last_error),
                    "IOAVServiceReadI2C(4A,%02X,%zu): 0x%08x", reg, length, r);
    return r ? -1 : 0;
}
static int native_write(void *context, uint8_t reg, uint8_t value) {
    Native *n = context;
    if (n->delay_us) usleep(n->delay_us);
    if (reg == 0xee) n->reset_started = true;
    IOReturn r = av_write(n->service, RTK_ISP_ADDRESS, reg, &value, 1);
    ++n->writes;
    trace_io(n, "write", reg, &value, 1, r);
    if (r) snprintf(n->last_error, sizeof(n->last_error),
                    "IOAVServiceWriteI2C(4A,%02X,%02X): 0x%08x", reg, value, r);
    return r ? -1 : 0;
}

typedef struct { uint8_t bytes[256]; uint32_t used; } ReadSample;
static int sample_sink(void *context, uint32_t offset, const uint8_t *data, size_t length) {
    ReadSample *sample = context;
    if (offset != sample->used || length > sizeof(sample->bytes) - sample->used) return -1;
    memcpy(sample->bytes + offset, data, length);
    sample->used += (uint32_t)length;
    return 0;
}

typedef struct {
    int fd;
    unsigned pass;
    uint32_t capacity, done;
    uint64_t last_progress;
    CC_SHA256_CTX hash;
    uint8_t *image;
    char error[256];
} DumpSink;

static int dump_sink(void *context, uint32_t offset, const uint8_t *data, size_t length) {
    DumpSink *s = context;
    if (offset != s->done || length > s->capacity - s->done) {
        snprintf(s->error, sizeof(s->error), "Unexpected dump offset."); return -1;
    }
    if (s->pass == 1) {
        if (write_all(s->fd, data, length)) {
            snprintf(s->error, sizeof(s->error), "File write: %s", strerror(errno)); return -1;
        }
        memcpy(s->image + offset, data, length);
    } else {
        uint8_t previous[RTK_MAX_CHUNK];
        size_t got = 0;
        while (got < length) {
            ssize_t n = pread(s->fd, previous + got, length - got, (off_t)(offset + got));
            if (n < 0 && errno == EINTR) continue;
            if (n <= 0) { snprintf(s->error, sizeof(s->error), "Reading first-pass dump failed."); return -1; }
            got += (size_t)n;
        }
        if (memcmp(previous, data, length)) {
            size_t i = 0; while (i < length && previous[i] == data[i]) ++i;
            snprintf(s->error, sizeof(s->error), "Two reads differ at 0x%06x: %02x vs %02x.",
                     offset + (unsigned)i, previous[i], data[i]);
            return -1;
        }
    }
    CC_SHA256_Update(&s->hash, data, (CC_LONG)length);
    s->done += (uint32_t)length;
    uint64_t now = milliseconds(NULL);
    if (now - s->last_progress >= 1000 || s->done == s->capacity) {
        fprintf(stderr, "Reading pass %u/2: %u / %u bytes (%.1f%%)\n", s->pass, s->done,
                s->capacity, 100.0 * s->done / s->capacity);
        s->last_progress = now;
    }
    return 0;
}

static bool has_marker(NSData *data, const char *marker) {
    NSData *m = [NSData dataWithBytes:marker length:strlen(marker)];
    return [data rangeOfData:m options:0 range:NSMakeRange(0, data.length)].location != NSNotFound;
}
static void usage(FILE *out) {
    fputs("g32x-dump 0.1 — Kuycon G32X flash reader (Apple Silicon, macOS 13+)\n"
          "\n"
          "  g32x-dump list\n"
          "  g32x-dump probe [--service 0xID] [--report probe.json]\n"
          "  g32x-dump id    [--service 0xID] [--report id.json]\n"
          "  g32x-dump dump  [--service 0xID] --output G32X-backup.bin\n"
          "  g32x-dump recover [--service 0xID]\n"
          "\n"
          "Common options: --delay-us 200; --trace trace.jsonl\n"
          "Dump options: --chunk 128 (1..256); --report file.json\n"
          "Without --service, exactly one G32X with valid EDID must be present.\n"
          "probe reads the ISP register. id and dump enter ISP and restart the\n"
          "monitor on exit. The picture may temporarily disappear.\n"
          "dump reads the detected capacity twice and never overwrites files.\n"
          "recover explicitly restarts a monitor already in ISP mode.\n"
          "Flash programming, erase and unprotect commands are unavailable.\n", out);
}

int main(int argc, const char *argv[]) { @autoreleasepool {
    if (argc < 2 || !strcmp(argv[1], "--help") || !strcmp(argv[1], "help")) { usage(stdout); return 0; }
    if (!strcmp(argv[1], "--version")) { puts("g32x-dump 0.1"); return 0; }
    NSString *command = [NSString stringWithUTF8String:argv[1]];
    if (![@[@"list", @"probe", @"id", @"dump", @"recover"] containsObject:command]) {
        usage(stderr); return 2;
    }
    NSMutableDictionary<NSString *, NSString *> *options = [NSMutableDictionary new];
    for (int i = 2; i < argc; ++i) {
        NSString *key = [NSString stringWithUTF8String:argv[i]];
        if (![@[@"--service", @"--output", @"--report", @"--chunk", @"--delay-us", @"--trace"] containsObject:key] || i+1 >= argc || options[key]) {
            fprintf(stderr, "Invalid or duplicate option: %s\n", argv[i]); return 2;
        }
        options[key] = [NSString stringWithUTF8String:argv[++i]];
    }
    bool is_dump = [command isEqualToString:@"dump"];
    if ((is_dump && !options[@"--output"]) || (!is_dump && (options[@"--output"] || options[@"--chunk"]))) {
        usage(stderr); return 2;
    }
    size_t chunk = 128;
    useconds_t delay = 200;
    for (NSString *key in @[@"--chunk", @"--delay-us", @"--service"]) {
        if (!options[key]) continue;
        const char *text = options[key].UTF8String;
        char *end = NULL; errno = 0;
        unsigned long long n = strtoull(text, &end, 0);
        if (errno || !text[0] || text[0] == '-' || !end || *end ||
            ([key isEqualToString:@"--chunk"] && (n < 1 || n > RTK_MAX_CHUNK)) ||
            ([key isEqualToString:@"--delay-us"] && n > 100000) ||
            ([key isEqualToString:@"--service"] && n == 0)) {
            fprintf(stderr, "Invalid value for %s\n", key.UTF8String); return 2;
        }
        if ([key isEqualToString:@"--chunk"]) chunk = (size_t)n;
        if ([key isEqualToString:@"--delay-us"]) delay = (useconds_t)n;
    }
    NSString *output = [options[@"--output"] stringByStandardizingPath];
    NSString *partial = output ? [output stringByAppendingString:@".partial"] : nil;
    NSString *report_path = [options[@"--report"] stringByStandardizingPath];
    if (is_dump && !report_path) report_path = [output stringByAppendingString:@".json"];
    int report_fd = -1, dump_fd = -1, lock_fd = -1;
    IOPMAssertionID display_awake = kIOPMNullAssertionID;
    IOPMAssertionID system_awake = kIOPMNullAssertionID;
    FILE *trace = NULL;
    if (report_path && (report_fd = reserve_file(report_path)) < 0) {
        fprintf(stderr, "Could not create report %s: %s\n", report_path.fileSystemRepresentation, strerror(errno)); return 6;
    }
    NSMutableDictionary *report = [@{@"tool_version": @"0.1", @"command": command, @"started_utc": utc_now(),
                                    @"i2c_address_7bit": @74, @"flash_mutation_commands_available": @NO,
                                    @"success": @NO} mutableCopy];
    Native native = {.delay_us = delay};
    RtkSession session;
    rtk_init(&session, (RtkIO){.context = &native, .read = native_read, .write = native_write,
                    .now_ms = milliseconds, .sleep_ms = sleep_ms, .cancelled = was_cancelled});
    int exit_code = 3;
    @try {
        if (!load_api()) @throw @"IOAVService API unavailable. This version requires Apple Silicon.";
        NSArray *inventory = displays();
        report[@"displays"] = inventory;
        if ([command isEqualToString:@"list"]) {
            NSData *json = [NSJSONSerialization dataWithJSONObject:inventory options:NSJSONWritingPrettyPrinted | NSJSONWritingSortedKeys error:NULL];
            fwrite(json.bytes, 1, json.length, stdout); puts("");
            if (!inventory.count) fprintf(stderr, "No external IOAV displays found.\n");
            exit_code = 0;
        } else {
            NSMutableArray *matches = [NSMutableArray new];
            for (NSDictionary *d in inventory) {
                if (![d[@"edid_valid"] boolValue] || ![d[@"ioav_openable"] boolValue] ||
                    ![d[@"name"] localizedCaseInsensitiveContainsString:@"G32X"] ||
                    ![d[@"manufacturer"] isEqualToString:@"KUY"]) continue;
                if (options[@"--service"] && [d[@"registry_id"] unsignedLongLongValue] !=
                    strtoull(options[@"--service"].UTF8String, NULL, 0)) continue;
                [matches addObject:d];
            }
            if (matches.count != 1) @throw @"Could not select a unique Kuycon G32X. Run list and specify --service if multiple units are connected. Use Terminal outside the sandbox.";
            NSDictionary *target = matches[0];
            report[@"display"] = target;
            fprintf(stderr, "Display: %s, service %s\n", [target[@"name"] UTF8String], [target[@"service_id"] UTF8String]);
            NSString *lock_path = [NSTemporaryDirectory() stringByAppendingPathComponent:
                                  [NSString stringWithFormat:@"g32x-isp-%llu.lock", [target[@"registry_id"] unsignedLongLongValue]]];
            lock_fd = open(lock_path.fileSystemRepresentation, O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW, 0600);
            if (lock_fd < 0 || flock(lock_fd, LOCK_EX | LOCK_NB)) @throw @"Another instance is using this display or the lock is unavailable.";
            native.service = open_display(target);
            native.identity = target;
            if (!native.service) @throw @"Could not reopen the same IOAV display and verify its EDID.";
            if (options[@"--trace"]) {
                int fd = reserve_file([options[@"--trace"] stringByStandardizingPath]);
                if (fd < 0) { exit_code = 6; @throw @"Could not create a new trace file."; }
                trace = fdopen(fd, "w");
                if (!trace) { close(fd); exit_code = 6; @throw @"Could not open the trace file."; }
                native.trace = trace;
            }
            if (is_dump) {
                struct stat info;
                if (lstat(output.fileSystemRepresentation, &info) == 0 || errno != ENOENT) {
                    exit_code = 6; @throw @"Output file already exists or the path is inaccessible.";
                }
                dump_fd = reserve_file(partial);
                if (dump_fd < 0) { exit_code = 6; @throw @"Could not create a new .partial file."; }
                report[@"requested_output"] = output;
                report[@"partial_file"] = partial;
            }
            if (IOPMAssertionCreateWithName(kIOPMAssertionTypePreventUserIdleDisplaySleep,
                        kIOPMAssertionLevelOn, CFSTR("G32X ISP diagnostic read"), &display_awake) ||
                IOPMAssertionCreateWithName(kIOPMAssertionTypePreventUserIdleSystemSleep,
                        kIOPMAssertionLevelOn, CFSTR("G32X ISP diagnostic read"), &system_awake))
                @throw @"Could not prevent automatic sleep of the Mac and display. ISP was not entered.";
            report[@"idle_sleep_prevented_during_session"] = @YES;
            struct sigaction action = {0}; action.sa_handler = stop_signal;
            sigemptyset(&action.sa_mask);
            sigaction(SIGINT, &action, NULL); sigaction(SIGTERM, &action, NULL); sigaction(SIGHUP, &action, NULL);
            if ([command isEqualToString:@"probe"]) {
                uint8_t mode;
                if (rtk_probe(&session, &mode)) @throw [NSString stringWithUTF8String:session.error];
                report[@"mode_register"] = @(mode);
                report[@"isp_already_active"] = @((mode & 0x80) != 0);
                report[@"isp_entry_tested"] = @NO;
                printf("Address 0x4A responds; register 6F = %02X. ISP was not entered.\n", mode);
                exit_code = 0;
            } else if ([command isEqualToString:@"recover"]) {
                if (rtk_recover(&session)) { exit_code = 7; @throw [NSString stringWithUTF8String:session.error]; }
                puts("Controller restarted; ISP bit cleared."); exit_code = 0;
            } else {
                exit_code = 4;
                fprintf(stderr, "Entering ISP for reading. The monitor will restart on completion.\n");
                if (rtk_enter(&session)) @throw [NSString stringWithUTF8String:session.error];
                RtkFlash flash;
                if (rtk_identify(&session, &flash)) @throw [NSString stringWithUTF8String:session.error];
                report[@"jedec_id"] = hex_data(flash.jedec, 3);
                report[@"capacity_bytes"] = @(flash.capacity);
                report[@"capacity_known"] = @(flash.capacity != 0);
                if (flash.family) report[@"flash_family"] = [NSString stringWithUTF8String:flash.family];
                if (flash.capacity)
                    printf("JEDEC ID: %02X %02X %02X; capacity: %u bytes\n", flash.jedec[0], flash.jedec[1], flash.jedec[2], flash.capacity);
                else
                    printf("JEDEC ID: %02X %02X %02X; capacity unknown\n", flash.jedec[0], flash.jedec[1], flash.jedec[2]);
                fflush(stdout);
                if (!is_dump) exit_code = 0;
                else {
                    if (!flash.capacity || flash.capacity < 0x200000)
                        @throw @"Capacity not verified for this G32X flash ID. ID recorded; skipping the assumed 2 MiB read.";
                    exit_code = 5;
                    /* Compare single-byte and chosen-size reads before a full
                     * dump. This catches API framing/offset quirks that could
                     * otherwise repeat deterministically in both full passes. */
                    ReadSample single = {0}, block = {0};
                    if (rtk_read_region(&session, 0, 256, 1, sample_sink, &single) ||
                        rtk_read_region(&session, 0, 256, chunk, sample_sink, &block))
                        @throw [NSString stringWithUTF8String:session.error];
                    if (single.used != 256 || block.used != 256 || memcmp(single.bytes, block.bytes, 256))
                        @throw @"Byte and block reads differ for the first 256 bytes. Full dump did not start.";
                    bool nonuniform = false;
                    for (size_t j = 1; j < 256; ++j) if (single.bytes[j] != single.bytes[0]) nonuniform = true;
                    if (!nonuniform) @throw @"The first 256 bytes are uniform. Could not validate the read; full dump did not start.";
                    report[@"single_byte_vs_block_read_verified"] = @YES;
                    report[@"first_256_sha256"] = sha_data([NSData dataWithBytes:single.bytes length:256]);
                    NSMutableData *image = [NSMutableData dataWithLength:flash.capacity];
                    DumpSink sink = {.fd = dump_fd, .capacity = flash.capacity, .image = image.mutableBytes};
                    NSString *first_hash = nil;
                    for (unsigned pass = 1; pass <= 2; ++pass) {
                        sink.pass = pass; sink.done = 0; sink.error[0] = 0; sink.last_progress = milliseconds(NULL);
                        CC_SHA256_Init(&sink.hash);
                        int r = rtk_read_region(&session, 0, flash.capacity, chunk, dump_sink, &sink);
                        report[[NSString stringWithFormat:@"pass%u_bytes", pass]] = @(sink.done);
                        unsigned char digest[CC_SHA256_DIGEST_LENGTH];
                        CC_SHA256_Final(digest, &sink.hash);
                        NSString *hash = hex_data(digest, sizeof(digest));
                        if (r) @throw (sink.error[0] ? [NSString stringWithUTF8String:sink.error] : [NSString stringWithUTF8String:session.error]);
                        if (pass == 1) {
                            first_hash = hash; report[@"sha256"] = hash;
                            if (fsync(dump_fd)) { exit_code = 6; @throw @"Could not synchronize the dump to disk."; }
                        } else {
                            report[@"verification_sha256"] = hash;
                            if (![first_hash isEqualToString:hash]) @throw @"SHA-256 digests of the two reads differ.";
                        }
                    }
                    report[@"two_full_reads_identical"] = @YES;
                    bool plausible = has_marker(image, "Kuycon G32X") && has_marker(image, "RTD2738");
                    report[@"g32x_firmware_markers_found"] = @(plausible);
                    if (!plausible) @throw @"Reads agree but the G32X/RTD2738 markers are missing. Data retained in .partial for analysis.";
                    if (fsync(dump_fd) || link(partial.fileSystemRepresentation, output.fileSystemRepresentation)) {
                        exit_code = 6; @throw @"Could not publish the dump without overwriting an existing file. The .partial file was retained.";
                    }
                    if (unlink(partial.fileSystemRepresentation)) report[@"partial_alias_remains"] = @YES;
                    report[@"dump_file"] = output;
                    report[@"dump_verified"] = @YES;
                    printf("Dump saved: %s\nSHA-256: %s\n", output.fileSystemRepresentation, first_hash.UTF8String);
                    exit_code = 0;
                }
            }
        }
    } @catch (id reason) {
        NSString *text = [reason isKindOfClass:[NSString class]] ? reason : [reason description];
        report[@"error"] = text;
        fprintf(stderr, "Error: %s\n", text.UTF8String);
    } @finally {
        if (session.entry_attempted && !session.reset_confirmed) {
            fprintf(stderr, "Leaving ISP: restarting the controller…\n");
            if (rtk_finish(&session)) {
                report[@"cleanup_error"] = [NSString stringWithUTF8String:session.cleanup_error];
                fprintf(stderr, "%s\n", session.cleanup_error);
                exit_code = 7;
            } else fprintf(stderr, "Normal mode confirmed.\n");
        }
        report[@"entry_attempted"] = @(session.entry_attempted);
        report[@"entered_mode"] = @(session.entered_mode);
        report[@"reset_attempted"] = @(session.reset_attempted);
        report[@"reset_confirmed"] = @(session.reset_confirmed);
        report[@"i2c_reads"] = @(native.reads);
        report[@"i2c_control_writes"] = @(native.writes);
        report[@"i2c_bytes_read"] = @(native.read_bytes);
        report[@"service_reopens_after_reset"] = @(native.service_reopens);
        if (native.last_error[0]) report[@"last_transport_error"] = [NSString stringWithUTF8String:native.last_error];
        if (interrupted && exit_code != 7) exit_code = 130;
        report[@"success"] = @(exit_code == 0);
        report[@"exit_code"] = @(exit_code);
        report[@"finished_utc"] = utc_now();
        if (dump_fd >= 0) { fsync(dump_fd); close(dump_fd); }
        if (trace) fclose(trace);
        if (native.service) CFRelease(native.service);
        if (lock_fd >= 0) { flock(lock_fd, LOCK_UN); close(lock_fd); }
        if (display_awake != kIOPMNullAssertionID) IOPMAssertionRelease(display_awake);
        if (system_awake != kIOPMNullAssertionID) IOPMAssertionRelease(system_awake);
        if (report_fd >= 0) {
            NSError *error = nil;
            NSData *json = [NSJSONSerialization dataWithJSONObject:report options:NSJSONWritingPrettyPrinted | NSJSONWritingSortedKeys error:&error];
            if (!json || write_all(report_fd, json.bytes, json.length) || write_all(report_fd, "\n", 1) || fsync(report_fd)) {
                fprintf(stderr, "Could not finalize the JSON report.\n");
                if (!exit_code) exit_code = 6;
            }
            close(report_fd);
        }
    }
    return exit_code;
}}
