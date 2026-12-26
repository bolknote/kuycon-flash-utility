#include "utest.h"
#include "../src/main.m"
#include "g32x_sfdp_fixture.h"
#include "cli_host_faults.h"

/* --- Virtual monitor / IOAVService mock state --- */

typedef struct {
    uint8_t regs[256];
    uint8_t id[3];
    uint8_t sfdp[256];
    uint8_t *flash;
    uint32_t flash_size;
    uint32_t cursor;
    bool dummy;
    uint64_t time_ms;
    unsigned delay_calls;
    unsigned reads, writes, resets;
    unsigned pm_create_calls, pm_release_calls;
    int pm_fail_on_call;
    bool load_api_ok;
    bool open_display_ok;
    bool invalidate_handle_on_reset;
    bool reset_stuck;
    bool enter_fails;
    bool identify_fails;
    bool probe_fails;
    bool mismatch_block_read;
    uint32_t block_fault_offset;
    uint32_t block_fault_len;
    uint32_t unreadable_sfdp_offset;
    uint32_t cancel_sfdp_offset;
    bool mismatch_pass2;
    bool uniform_first_256;
    bool omit_markers;
    bool cancel_during_pass1;
    unsigned cancel_on_read;
    bool cancel_on_reset_write;
    uint64_t active_service_token;
    uint64_t valid_service_token;
    bool reset_happened;
} Env;

static Env env;
static NSArray<NSDictionary *> *env_inventory;
static NSArray<NSDictionary *> *env_inventory_after_reset;

static NSData *make_edid(const char mfr[3], uint16_t product, const char *name,
                         uint8_t extensions, bool bad_checksum, uint8_t name_byte4,
                         const char *raw_name13) {
    size_t total = (size_t)(extensions + 1) * 128;
    NSMutableData *d = [NSMutableData dataWithLength:total];
    uint8_t *p = d.mutableBytes;
    const uint8_t magic[] = {0, 255, 255, 255, 255, 255, 255, 0};
    memcpy(p, magic, 8);
    uint16_t v = (uint16_t)(((mfr[0] - 'A' + 1) << 10) |
                            ((mfr[1] - 'A' + 1) << 5) |
                            (mfr[2] - 'A' + 1));
    p[8] = (uint8_t)(v >> 8);
    p[9] = (uint8_t)(v & 0xff);
    p[10] = (uint8_t)(product & 0xff);
    p[11] = (uint8_t)(product >> 8);
    if (name || raw_name13) {
        p[54] = 0; p[55] = 0; p[56] = 0; p[57] = 0xfc; p[58] = name_byte4;
        if (raw_name13) {
            memcpy(p + 59, raw_name13, 13);
        } else {
            memset(p + 59, ' ', 13);
            size_t n = strlen(name);
            if (n > 13) n = 13;
            memcpy(p + 59, name, n);
            if (n < 13) p[59 + n] = '\n';
        }
    }
    p[126] = extensions;
    for (size_t off = 0; off < total; off += 128) {
        unsigned sum = 0;
        for (size_t j = 0; j < 127; ++j) sum += p[off + j];
        p[off + 127] = (uint8_t)((256 - (sum & 255)) & 255);
    }
    if (bad_checksum) p[total - 1] ^= 1;
    return d;
}

static NSDictionary *make_display(uint64_t rid, NSString *path, const char mfr[3],
                                  const char *name, bool openable) {
    NSData *edid = make_edid(mfr, 12838, name, 1, false, 0, NULL);
    NSMutableDictionary *d = [describe_edid(edid) mutableCopy];
    d[@"service_id"] = [NSString stringWithFormat:@"0x%llx", (unsigned long long)rid];
    d[@"registry_id"] = @(rid);
    d[@"registry_path"] = path;
    d[@"ioav_openable"] = openable ? @YES : @NO;
    d[@"edid_status"] = @"0x00000000";
    return d;
}

static uint64_t mock_now_ms(void *ctx) { (void)ctx; return env.time_ms; }
static void mock_sleep_ms(void *ctx, unsigned ms) { (void)ctx; env.time_ms += ms; }
static void mock_usleep(useconds_t us) { (void)us; ++env.delay_calls; }
static bool mock_load_api(void) { return env.load_api_ok; }

static NSArray<NSDictionary *> *mock_displays(void) {
    if (env.reset_happened && env_inventory_after_reset) return env_inventory_after_reset;
    return env_inventory ?: @[];
}

static CFTypeRef mock_open_display(NSDictionary *display) {
    if (!env.open_display_ok) return NULL;
    uint64_t rid = [display[@"registry_id"] unsignedLongLongValue];
    env.active_service_token = rid;
    env.valid_service_token = rid;
    return (CFTypeRef)CFRetain((__bridge CFTypeRef)@(rid));
}

static IOReturn mock_pm_create(CFStringRef type, IOPMAssertionLevel level,
                               CFStringRef name, IOPMAssertionID *out_id) {
    (void)type; (void)level; (void)name;
    ++env.pm_create_calls;
    if (env.pm_fail_on_call && (int)env.pm_create_calls == env.pm_fail_on_call)
        return kIOReturnError;
    *out_id = (IOPMAssertionID)(100 + env.pm_create_calls);
    return kIOReturnSuccess;
}

static IOReturn mock_pm_release(IOPMAssertionID assertion_id) {
    (void)assertion_id;
    ++env.pm_release_calls;
    return kIOReturnSuccess;
}

static IOReturn mock_av_read(CFTypeRef service, uint32_t addr, uint32_t reg,
                             void *buf, uint32_t len) {
    (void)addr;
    ++env.reads;
    ++env.time_ms;
    if (env.reads == env.cancel_on_read) stop_signal(SIGINT);
    uint64_t tok = [(__bridge NSNumber *)service unsignedLongLongValue];
    if (tok != env.valid_service_token) return (IOReturn)0x10000003;
    if (env.probe_fails && reg == 0x6f) return kIOReturnIOError;
    uint8_t *out = buf;
    if (reg == 0x70) {
        for (uint32_t i = 0; i < len; ++i) {
            if (env.dummy) {
                out[i] = 0xdd;
                env.dummy = false;
            } else {
                uint32_t idx = env.cursor % env.flash_size;
                uint8_t b = env.flash[idx];
                if (env.mismatch_block_read && len > 1 && idx == 17) b ^= 0xff;
                if (env.block_fault_offset && idx == env.block_fault_offset &&
                    len > 1 && (!env.block_fault_len || len == env.block_fault_len)) b ^= 1;
                if (env.mismatch_pass2 && env.reads > 9000 && idx == 4096) b ^= 0x55;
                out[i] = b;
            }
            env.cursor = (env.cursor + 1u) & 0xffffffu;
        }
        if (env.cancel_during_pass1 && env.reads > 400) interrupted = 1;
        return kIOReturnSuccess;
    }
    if (reg >= 0x67 && reg <= 0x69) {
        if (env.identify_fails) return kIOReturnIOError;
        if (env.regs[0x61] == 0x5a) {
            if (env.cursor == env.cancel_sfdp_offset) stop_signal(SIGINT);
            if (env.cursor == env.unreadable_sfdp_offset) return kIOReturnIOError;
            uint32_t off = env.cursor + reg - 0x68;
            out[0] = off < sizeof(env.sfdp) ? env.sfdp[off] : 0xff;
        } else {
            out[0] = env.id[reg - 0x67];
        }
        return kIOReturnSuccess;
    }
    out[0] = env.regs[reg & 0xff];
    return kIOReturnSuccess;
}

static IOReturn mock_av_write(CFTypeRef service, uint32_t addr, uint32_t reg,
                              void *buf, uint32_t len) {
    (void)addr; (void)len;
    ++env.writes;
    ++env.time_ms;
    uint64_t tok = [(__bridge NSNumber *)service unsignedLongLongValue];
    if (tok != env.valid_service_token) return (IOReturn)0x10000003;
    uint8_t v = ((const uint8_t *)buf)[0];
    switch (reg) {
        case 0x6f:
            if (env.enter_fails) return kIOReturnIOError;
            env.regs[0x6f] = (uint8_t)(v | 0x92);
            return kIOReturnSuccess;
        case 0xee:
            ++env.resets;
            if (env.cancel_on_reset_write) interrupted = 1;
            env.reset_happened = true;
            if (!env.reset_stuck) env.regs[0x6f] = 0x00;
            if (env.invalidate_handle_on_reset) {
                env.valid_service_token = 0; /* force reconnect_after_reset */
                return (IOReturn)0x10000003;
            }
            return kIOReturnSuccess;
        case 0x60:
            env.regs[0x60] = (uint8_t)(v & 0xfe);
            return kIOReturnSuccess;
        case 0x61:
        case 0x6a:
        case 0x6c:
            env.regs[reg] = v;
            return kIOReturnSuccess;
        case 0x64:
        case 0x65:
        case 0x66:
            env.regs[reg] = v;
            if (reg == 0x66) {
                env.cursor = ((uint32_t)env.regs[0x64] << 16) |
                             ((uint32_t)env.regs[0x65] << 8) | env.regs[0x66];
                env.dummy = true;
            }
            return kIOReturnSuccess;
        default:
            return kIOReturnUnsupported;
    }
}

static void reset_env(void) {
    free(env.flash);
    env_inventory = nil;
    env_inventory_after_reset = nil;
    memset(&env, 0, sizeof(env));
    env.unreadable_sfdp_offset = UINT32_MAX;
    env.cancel_sfdp_offset = UINT32_MAX;
    load_g32x_sfdp(env.sfdp);
    interrupted = 0;
    env.load_api_ok = true;
    env.open_display_ok = true;
    env.regs[0x6f] = 0x00;
    env.regs[0x6c] = 0x45;
    env.id[0] = 0xc2; env.id[1] = 0x20; env.id[2] = 0x15; /* Macronix 2 MiB */
    env.flash_size = 0x200000;
    env.flash = malloc(env.flash_size);
    for (uint32_t i = 0; i < env.flash_size; ++i)
        env.flash[i] = (uint8_t)((i * 31u) ^ (i >> 8) ^ (i >> 16) ^ 0x5au);
    memcpy(env.flash + 0x1000, "Kuycon G32X", 11);
    memcpy(env.flash + 0x2000, "RTD2738", 7);

    NSString *path = @"IOService:/dcpext0/DCPAVServiceProxy";
    env_inventory = @[make_display(0x100026affULL, path, "KUY", "Kuycon G32X", true)];
    env_inventory_after_reset = @[make_display(0x100026bd3ULL, path, "KUY", "Kuycon G32X", true)];

    test_load_api_fn = mock_load_api;
    test_displays_fn = mock_displays;
    test_open_display_fn = mock_open_display;
    test_now_ms_fn = mock_now_ms;
    test_sleep_ms_fn = mock_sleep_ms;
    test_usleep_fn = mock_usleep;
    test_pm_create_fn = mock_pm_create;
    test_pm_release_fn = mock_pm_release;
    test_renamex_np_fn = NULL;
    test_link_fn = NULL;
    test_unlink_fn = NULL;
    test_lock_fstat = NULL;
    test_skip_sigaction = true;
    av_read = mock_av_read;
    av_write = mock_av_write;
}

static NSString *make_temp_dir(void) {
    char tmpl[] = "/tmp/g32x-utest-XXXXXX";
    char *dir = mkdtemp(tmpl);
    return dir ? [NSString stringWithUTF8String:dir] : nil;
}

static void remove_dir(NSString *dir) {
    if (dir) [[NSFileManager defaultManager] removeItemAtPath:dir error:nil];
}

static NSDictionary *read_json(NSString *path) {
    NSData *d = [NSData dataWithContentsOfFile:path];
    if (!d) return nil;
    return [NSJSONSerialization JSONObjectWithData:d options:0 error:nil];
}

static int run_main_quiet(NSArray<NSString *> *args) {
    int count = (int)args.count + 1;
    const char **argv = calloc((size_t)count, sizeof(char *));
    argv[0] = "g32x-dump";
    for (NSUInteger i = 0; i < args.count; ++i) argv[i + 1] = args[i].UTF8String;
    fflush(stdout);
    fflush(stderr);
    int saved_out = dup(STDOUT_FILENO);
    int saved_err = dup(STDERR_FILENO);
    int devnull = open("/dev/null", O_WRONLY);
    dup2(devnull, STDOUT_FILENO);
    dup2(devnull, STDERR_FILENO);
    close(devnull);
    int rc = g32x_main(count, argv);
    fflush(stdout);
    fflush(stderr);
    dup2(saved_out, STDOUT_FILENO);
    dup2(saved_err, STDERR_FILENO);
    close(saved_out);
    close(saved_err);
    free(argv);
    return rc;
}

/* --- Fault injection helpers for publish_dump --- */
static int fail_renamex_errno;
static int fail_link_errno;
static int fail_unlink_errno;

static int stub_renamex(const char *s, const char *d, unsigned int f) {
    if (fail_renamex_errno) { errno = fail_renamex_errno; return -1; }
    return renamex_np(s, d, f);
}
static int interrupt_after_dump_rename(const char *src, const char *dst, unsigned flags) {
    int rc = renamex_np(src, dst, flags);
    if (rc == 0) {
        test_renamex_np_fn = NULL;
        stop_signal(SIGINT);
    }
    return rc;
}
static int stub_link(const char *s, const char *d) {
    if (fail_link_errno) { errno = fail_link_errno; return -1; }
    return link(s, d);
}
static int stub_unlink(const char *p) {
    if (fail_unlink_errno) { errno = fail_unlink_errno; return -1; }
    return unlink(p);
}

/* --- Helper & EDID unit tests --- */

UTEST(helpers, hex_sha_utc_markers_and_path_validation) {
    const uint8_t bytes[] = {0x00, 0xab, 0xff};
    UT_ASSERT_STR_EQ(hex_data(bytes, sizeof(bytes)).UTF8String, "00abff");
    NSData *abc = [@"abc" dataUsingEncoding:NSUTF8StringEncoding];
    UT_ASSERT_STR_EQ(sha_data(abc).UTF8String,
                     "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad");
    UT_ASSERT(utc_now().length >= 20);

    NSData *blob = [@"hello Kuycon G32X world" dataUsingEncoding:NSUTF8StringEncoding];
    UT_ASSERT(has_marker(blob, "Kuycon G32X"));
    UT_ASSERT(!has_marker(blob, "RTD2738"));

    UT_ASSERT(valid_file_arg(@"backup.bin"));
    UT_ASSERT(valid_file_arg(@"/tmp/backup.bin"));
    UT_ASSERT(!valid_file_arg(nil));
    UT_ASSERT(!valid_file_arg(@""));
    UT_ASSERT(!valid_file_arg(@"dir/"));
    UT_ASSERT(!valid_file_arg(@"."));
    UT_ASSERT(!valid_file_arg(@".."));
    UT_ASSERT(!valid_file_arg(@"/"));
    UT_ASSERT(!valid_file_arg(@"~"));
    UT_ASSERT(!valid_file_arg(@"~/backup.bin"));

    unsigned long long parsed = 0;
    UT_ASSERT(parse_u64("064", false, &parsed) && parsed == 64); /* decimal, not octal */
    UT_ASSERT(parse_u64("08", false, &parsed) && parsed == 8);
    UT_ASSERT(!parse_u64("0x10", false, &parsed));
    UT_ASSERT(parse_u64("0x10", true, &parsed) && parsed == 16);
    UT_ASSERT(!parse_u64("0x", true, &parsed));

    UT_ASSERT([output_path_key(@"foo.bin") isEqual:output_path_key(@"./foo.bin")]);

    interrupted = 0;
    UT_ASSERT(!was_cancelled(NULL));
    stop_signal(SIGINT);
    UT_ASSERT(was_cancelled(NULL));
    interrupted = 0;

    /* Missing test hooks must leave hardware unavailable. */
    test_now_ms_fn = NULL;
    test_sleep_ms_fn = NULL;
    test_usleep_fn = NULL;
    test_load_api_fn = NULL;
    uint64_t t0 = milliseconds(NULL);
    sleep_ms(NULL, 1);
    delay_micros(1);
    UT_ASSERT(milliseconds(NULL) >= t0);
    UT_ASSERT(!load_api());
}

UTEST(edid, parses_valid_and_rejects_malformed_descriptors) {
    NSData *good = make_edid("KUY", 12838, "Kuycon G32X", 2, false, 0, NULL);
    NSDictionary *d = describe_edid(good);
    UT_ASSERT([d[@"edid_valid"] boolValue]);
    UT_ASSERT_EQ_INT([d[@"edid_bytes"] intValue], 384);
    UT_ASSERT_STR_EQ([d[@"manufacturer"] UTF8String], "KUY");
    UT_ASSERT_EQ_INT([d[@"product_id"] intValue], 12838);
    UT_ASSERT_STR_EQ([d[@"name"] UTF8String], "Kuycon G32X");

    /* Bad checksum. */
    NSData *bad_csum = make_edid("KUY", 12838, "Kuycon G32X", 0, true, 0, NULL);
    UT_ASSERT(![describe_edid(bad_csum)[@"edid_valid"] boolValue]);

    /* Too short / non-multiple of 128. */
    UT_ASSERT(![describe_edid([NSData dataWithBytes:"abc" length:3])[@"edid_valid"] boolValue]);

    /* Wrong extension count (header says 2 extensions = 384B, only 128B given). */
    NSMutableData *trunc = [[make_edid("KUY", 12838, "Kuycon G32X", 2, false, 0, NULL)
                             subdataWithRange:NSMakeRange(0, 128)] mutableCopy];
    UT_ASSERT(![describe_edid(trunc)[@"edid_valid"] boolValue]);

    /* Non-zero byte 4 in 0xFC descriptor must be ignored. */
    NSData *bad_flag = make_edid("KUY", 12838, "Kuycon G32X", 0, false, 0x01, NULL);
    UT_ASSERT_NULL(describe_edid(bad_flag)[@"name"]);

    /* Name terminated by LF followed by garbage must stop at LF. */
    char lf_garbage[13] = {'G','3','2','X','\n','X','Y','Z',' ',' ',' ',' ',' '};
    NSData *lf_edid = make_edid("KUY", 12838, NULL, 0, false, 0, lf_garbage);
    UT_ASSERT_STR_EQ([describe_edid(lf_edid)[@"name"] UTF8String], "G32X");

    /* Name terminated by NUL followed by garbage must stop at NUL. */
    char nul_garbage[13] = {'G','3','2','X','\0','B','A','D',' ',' ',' ',' ',' '};
    NSData *nul_edid = make_edid("KUY", 12838, NULL, 0, false, 0, nul_garbage);
    UT_ASSERT_STR_EQ([describe_edid(nul_edid)[@"name"] UTF8String], "G32X");

    /* Non-ASCII bytes in name are handled safely without crashing. */
    char non_ascii[13] = {'G','3','2',(char)0xff,' ',' ',' ',' ',' ',' ',' ',' ',' '};
    NSData *na_edid = make_edid("KUY", 12838, NULL, 0, false, 0, non_ascii);
    UT_ASSERT([describe_edid(na_edid)[@"edid_valid"] boolValue]);
}

/* --- File publish & sink unit tests --- */

UTEST(files, publish_dump_requires_exclusive_rename_or_link) {
    reset_env();
    NSString *dir = make_temp_dir();
    UT_ASSERT_NOT_NULL(dir);
    NSString *src = [dir stringByAppendingPathComponent:@"a.bin.partial"];
    NSString *dst = [dir stringByAppendingPathComponent:@"a.bin"];

    /* 1. Normal renamex_np success. */
    [@"data1" writeToFile:src atomically:NO encoding:NSUTF8StringEncoding error:nil];
    NSMutableDictionary *rep = [NSMutableDictionary new];
    UT_ASSERT_EQ_INT(publish_dump(src, dst, rep), 0);
    UT_ASSERT([[NSFileManager defaultManager] fileExistsAtPath:dst]);
    UT_ASSERT(![[NSFileManager defaultManager] fileExistsAtPath:src]);

    /* 2. EEXIST on renamex_np never overwrites dst. */
    [@"data2" writeToFile:src atomically:NO encoding:NSUTF8StringEncoding error:nil];
    UT_ASSERT_EQ_INT(publish_dump(src, dst, rep), -1);
    UT_ASSERT_STR_EQ([[NSString stringWithContentsOfFile:dst encoding:NSUTF8StringEncoding error:nil] UTF8String], "data1");
    unlink(dst.fileSystemRepresentation);

    /* 3. ENOTSUP on renamex_np -> link + unlink fallback. */
    test_renamex_np_fn = stub_renamex;
    test_link_fn = stub_link;
    test_unlink_fn = stub_unlink;
    fail_renamex_errno = ENOTSUP; fail_link_errno = 0; fail_unlink_errno = 0;
    UT_ASSERT_EQ_INT(publish_dump(src, dst, rep), 0);
    UT_ASSERT([[NSFileManager defaultManager] fileExistsAtPath:dst]);
    UT_ASSERT(![[NSFileManager defaultManager] fileExistsAtPath:src]);
    unlink(dst.fileSystemRepresentation);

    /* 4. link succeeds, unlink fails -> partial_alias_remains = YES. */
    [@"data3" writeToFile:src atomically:NO encoding:NSUTF8StringEncoding error:nil];
    fail_unlink_errno = EPERM;
    rep = [NSMutableDictionary new];
    UT_ASSERT_EQ_INT(publish_dump(src, dst, rep), 0);
    UT_ASSERT([rep[@"partial_alias_remains"] boolValue]);
    unlink(src.fileSystemRepresentation);
    unlink(dst.fileSystemRepresentation);

    /* 5. link fails with EEXIST -> returns -1. */
    [@"data4" writeToFile:src atomically:NO encoding:NSUTF8StringEncoding error:nil];
    [@"keep" writeToFile:dst atomically:NO encoding:NSUTF8StringEncoding error:nil];
    fail_link_errno = 0; fail_unlink_errno = 0;
    UT_ASSERT_EQ_INT(publish_dump(src, dst, rep), -1);
    UT_ASSERT_STR_EQ([[NSString stringWithContentsOfFile:dst encoding:NSUTF8StringEncoding error:NULL] UTF8String], "keep");
    unlink(dst.fileSystemRepresentation);

    /* Without either exclusive operation, retain the verified source. */
    fail_link_errno = ENOTSUP;
    UT_ASSERT_EQ_INT(publish_dump(src, dst, rep), -1);
    UT_ASSERT(![[NSFileManager defaultManager] fileExistsAtPath:dst]);
    UT_ASSERT_STR_EQ([[NSString stringWithContentsOfFile:src encoding:NSUTF8StringEncoding error:NULL] UTF8String], "data4");
    fail_renamex_errno = EINVAL;
    fail_link_errno = EPERM;
    UT_ASSERT_EQ_INT(publish_dump(src, dst, rep), -1);

    fail_renamex_errno = EACCES;
    UT_ASSERT_EQ_INT(publish_dump(src, dst, rep), -1);

    remove_dir(dir);
}

UTEST(sinks, sample_sink_and_dump_sink_error_paths) {
    ReadSample rs = {0};
    uint8_t buf[32] = {1, 2, 3, 4};
    UT_ASSERT_EQ_INT(sample_sink(&rs, 1, buf, 4), -1);
    UT_ASSERT_EQ_INT(sample_sink(&rs, 0, buf, 4), 0);
    UT_ASSERT_EQ_INT(sample_sink(&rs, 4, buf, 253), -1);

    NSString *dir = make_temp_dir();
    NSString *f = [dir stringByAppendingPathComponent:@"sink.bin"];
    int fd = reserve_file(f);
    UT_ASSERT(fd >= 0);
    uint8_t img[64] = {0};
    DumpSink ds = {.fd = fd, .pass = 1, .capacity = 32, .image = img};
    CC_SHA256_Init(&ds.hash);
    UT_ASSERT_EQ_INT(dump_sink(&ds, 1, buf, 4), -1);
    UT_ASSERT_STR_CONTAINS(ds.error, "Unexpected dump offset");
    UT_ASSERT_EQ_INT(dump_sink(&ds, 0, buf, RTK_MAX_CHUNK + 1), -1);
    UT_ASSERT_EQ_INT(dump_sink(&ds, 0, buf, 32), 0);
    UT_ASSERT(!ds.file_error);

    /* Pass 2 byte mismatch reports exact offset. */
    ds.pass = 2; ds.done = 0; ds.error[0] = 0;
    CC_SHA256_Init(&ds.hash);
    buf[3] ^= 0xff;
    UT_ASSERT_EQ_INT(dump_sink(&ds, 0, buf, 32), -1);
    UT_ASSERT(!ds.file_error);
    UT_ASSERT_STR_CONTAINS(ds.error, "0x000003");
    close(fd);

    /* Closed fd triggers file_error on both pass 1 and pass 2. */
    ds.fd = -1; ds.pass = 1; ds.done = 0; ds.file_error = false; ds.error[0] = 0;
    UT_ASSERT_EQ_INT(dump_sink(&ds, 0, buf, 4), -1);
    UT_ASSERT(ds.file_error);

    ds.pass = 2; ds.done = 0; ds.file_error = false; ds.error[0] = 0;
    UT_ASSERT_EQ_INT(dump_sink(&ds, 0, buf, 4), -1);
    UT_ASSERT(ds.file_error);

    remove_dir(dir);
}

UTEST(transport, native_read_reconnect_and_trace_accounting) {
    reset_env();
    NSString *dir = make_temp_dir();
    NSString *trace_file = [dir stringByAppendingPathComponent:@"t.jsonl"];
    FILE *tf = fopen(trace_file.fileSystemRepresentation, "w");
    UT_ASSERT_NOT_NULL(tf);

    NSDictionary *disp = env_inventory[0];
    Native n = {.registry_lock_fd = -1,
                .identity = (CFDictionaryRef)CFRetain((__bridge CFDictionaryRef)disp),
                .delay_us = 100, .trace = tf};
    UT_ASSERT(open_locked_display(&n, disp));
    /* FIFO read failure must NOT trigger reconnect even when reset_started=true. */
    n.reset_started = true;
    env.valid_service_token = 0;
    uint8_t byte = 0;
    UT_ASSERT_EQ_INT(native_read(&n, 0x70, &byte, 1), -1);
    UT_ASSERT_EQ_U64(n.service_reopens, 0);
    UT_ASSERT_EQ_U64(n.reads, 1);
    UT_ASSERT(env.delay_calls >= 1);

    /* Status 0x6F read failure DOES reconnect and logs both attempts. */
    env.reset_happened = true;
    UT_ASSERT_EQ_INT(native_read(&n, 0x6f, &byte, 1), 0);
    UT_ASSERT_EQ_U64(n.service_reopens, 1);
    UT_ASSERT_EQ_U64(n.reads, 3);

    /* Reconnect rejects ambiguous/empty displays or open failure. */
    env_inventory_after_reset = @[];
    UT_ASSERT(!reconnect_after_reset(&n));
    env_inventory_after_reset = @[disp];
    env.open_display_ok = false;
    UT_ASSERT(!reconnect_after_reset(&n));

    fclose(tf);
    NSString *tr = [NSString stringWithContentsOfFile:trace_file encoding:NSUTF8StringEncoding error:nil];
    NSArray *lines = [[tr stringByTrimmingCharactersInSet:[NSCharacterSet newlineCharacterSet]]
                      componentsSeparatedByString:@"\n"];
    /* 1 failed 0x70 + 1 failed 0x6f + 1 reopen event + 1 succeeded 0x6f = 4 lines */
    UT_ASSERT_EQ_U64(lines.count, 4);

    CFRelease(n.service);
    CFRelease(n.identity);
    release_service_lock(&n);
    remove_dir(dir);
}

/* --- End-to-end g32x_main integration tests --- */

UTEST(transport, replacement_service_must_hold_its_registry_lock) {
    reset_env();
    NSDictionary *first = env_inventory[0];
    NSString *first_id = [first[@"registry_id"] stringValue];
    NSString *next_id = [env_inventory_after_reset[0][@"registry_id"] stringValue];
    Native n = {.registry_lock_fd = -1, .identity = (__bridge CFDictionaryRef)first};
    UT_ASSERT(open_locked_display(&n, first));
    UT_ASSERT(open_locked_display(&n, first));  /* Reusing the same locked ID. */
    UT_ASSERT_EQ_INT(acquire_display_lock(first_id), -1);

    int competing = acquire_display_lock(next_id);
    UT_ASSERT(competing >= 0);
    env.reset_happened = true;
    UT_ASSERT(!reconnect_after_reset(&n));
    UT_ASSERT_EQ_U64(n.service_reopens, 0);
    close(competing);
    env.open_display_ok = false;
    UT_ASSERT(!reconnect_after_reset(&n));
    UT_ASSERT_EQ_INT(acquire_display_lock(first_id), -1);
    int available = acquire_display_lock(next_id);
    UT_ASSERT(available >= 0);
    close(available);
    env.open_display_ok = true;
    UT_ASSERT(reconnect_after_reset(&n));
    UT_ASSERT_EQ_INT(acquire_display_lock(next_id), -1);
    int released = acquire_display_lock(first_id);
    UT_ASSERT(released >= 0);
    close(released);
    release_service_lock(&n);
    CFRelease(n.service);
}

static int stat_as_another_owner(int fd, struct stat *st) {
    int rc = fstat(fd, st);
    if (!rc) st->st_uid = geteuid() ^ 1u;
    return rc;
}

UTEST(files, lock_is_readable_between_accounts_and_still_exclusive) {
    reset_env();
    NSString *key = @"shared-accounts";
    mode_t previous = umask(077);
    int owner = acquire_display_lock(key);
    umask(previous);
    UT_ASSERT(owner >= 0);
    struct stat first, second;
    UT_ASSERT_EQ_INT(fstat(owner, &first), 0);
    UT_ASSERT_EQ_U64(first.st_mode & 0777, 0644);
    test_lock_fstat = stat_as_another_owner;
    int busy = acquire_display_lock(key);
    close(owner);
    int next = acquire_display_lock(key);
    test_lock_fstat = NULL;
    UT_ASSERT_EQ_INT(busy, -1);
    UT_ASSERT(next >= 0);
    UT_ASSERT_EQ_INT(fstat(next, &second), 0);
    UT_ASSERT_EQ_U64(first.st_ino, second.st_ino);

    /* Migrate an empty lock left private by an earlier version. */
    UT_ASSERT_EQ_INT(fchmod(next, 0600), 0);
    close(next);
    next = acquire_display_lock(key);
    UT_ASSERT(next >= 0 && !fstat(next, &second));
    UT_ASSERT_EQ_U64(second.st_mode & 0777, 0644);
    close(next);
}

UTEST(files, report_staging_reserves_the_name_and_never_replaces_a_competitor) {
    reset_env();
    NSString *dir = make_temp_dir(), *report = [dir stringByAppendingPathComponent:@"plan.json"];
    NSString *stage = [report stringByAppendingString:@".partial"];
    int fd = reserve_report(report, stage);
    UT_ASSERT(fd >= 0 && ![NSFileManager.defaultManager fileExistsAtPath:report]);
    UT_ASSERT_EQ_INT(reserve_report(report, stage), -1);
    UT_ASSERT([@"existing" writeToFile:report atomically:NO encoding:NSUTF8StringEncoding error:nil]);
    NSDictionary *result = @{@"success": @YES, @"exit_code": @0, @"backup_sha256": @"abc",
                             @"recovery_guards": @[@"guard"]};
    UT_ASSERT(!finish_report(fd, stage, report, result));
    UT_ASSERT([NSFileManager.defaultManager fileExistsAtPath:stage]);
    NSDictionary *saved = read_json(stage);
    UT_ASSERT([saved[@"success"] isEqual:@NO]);
    UT_ASSERT([saved[@"exit_code"] isEqual:@6] && [saved[@"operation_exit_code"] isEqual:@0]);
    UT_ASSERT(saved[@"report_error"] && [saved[@"backup_sha256"] isEqual:result[@"backup_sha256"]]);
    UT_ASSERT([saved[@"recovery_guards"] isEqual:result[@"recovery_guards"]]);
    UT_ASSERT([[NSString stringWithContentsOfFile:report encoding:NSUTF8StringEncoding error:nil] isEqual:@"existing"]);
    UT_ASSERT_EQ_INT(unlink(stage.fileSystemRepresentation), 0);

    /* A renamed or replaced staging file belongs to its new writer. */
    UT_ASSERT_EQ_INT(unlink(report.fileSystemRepresentation), 0);
    fd = reserve_report(report, stage);
    UT_ASSERT(fd >= 0);
    UT_ASSERT_EQ_INT(unlink(stage.fileSystemRepresentation), 0);
    UT_ASSERT([@"other" writeToFile:stage atomically:NO encoding:NSUTF8StringEncoding error:nil]);
    UT_ASSERT(!finish_report(fd, stage, report, result));
    UT_ASSERT(![NSFileManager.defaultManager fileExistsAtPath:report]);
    UT_ASSERT([[NSString stringWithContentsOfFile:stage encoding:NSUTF8StringEncoding error:nil] isEqual:@"other"]);
    remove_dir(dir);
}

UTEST(main_flow, display_selection_requires_the_exact_product_and_model_name) {
    reset_env();
    NSString *path = @"IOService:/dcp0";
    NSDictionary *other = make_display(0x1111, path, "KUY", "Kuycon G32X2", true);
    NSMutableDictionary *wrong_product = [make_display(0x2222, path, "KUY", "Kuycon G32X", true) mutableCopy];
    [wrong_product addEntriesFromDictionary:describe_edid(make_edid("KUY", 17777, "Kuycon G32X", 0, false, 0, NULL))];
    for (NSDictionary *display in @[other, wrong_product]) {
        env_inventory = @[display];
        UT_ASSERT_EQ_INT(run_main_quiet(@[@"id"]), 3);
        UT_ASSERT_EQ_INT(run_main_quiet(@[@"id", @"--service", display[@"service_id"]]), 3);
        UT_ASSERT(!env.reads && !env.writes && !env.resets);
    }
    env_inventory = @[other, wrong_product, make_display(0x3333, path, "KUY", "G32X", true)];
    UT_ASSERT_EQ_INT(run_main_quiet(@[@"probe"]), 0);
    UT_ASSERT_EQ_U64(env.active_service_token, 0x3333);
}

UTEST(main_flow, load_api_display_selection_lock_and_pm_assertions) {
    reset_env();
    NSString *dir = make_temp_dir();

    /* load_api unavailable -> exit 3. */
    env.load_api_ok = false;
    UT_ASSERT_EQ_INT(run_main_quiet(@[@"list"]), 3);
    env.load_api_ok = true;

    /* Multiple G32X displays without --service -> exit 3; with --service -> succeeds. */
    env_inventory = @[
        make_display(0x1111, @"IOService:/dcp0", "KUY", "Kuycon G32X", true),
        make_display(0x2222, @"IOService:/dcp1", "KUY", "Kuycon G32X", true),
    ];
    UT_ASSERT_EQ_INT(run_main_quiet(@[@"probe"]), 3);
    UT_ASSERT_EQ_INT(run_main_quiet(@[@"probe", @"--service", @"0x9999"]), 3);
    UT_ASSERT_EQ_INT(run_main_quiet(@[@"probe", @"--service", @"0x2222"]), 0);

    /* Lock keyed on registry_path blocks concurrent access even with a new registry_id. */
    NSString *path = @"IOService:/dcpext0/DCPAVServiceProxy";
    env_inventory = @[make_display(0xaaaa, path, "KUY", "Kuycon G32X", true)];
    NSString *lock_hash = sha_data([path dataUsingEncoding:NSUTF8StringEncoding]);
    NSString *lock_path = [test_lock_directory stringByAppendingPathComponent:
                           [NSString stringWithFormat:@"g32x-device-%@.lock", [lock_hash substringToIndex:16]]];
    int lfd = open(lock_path.fileSystemRepresentation, O_CREAT | O_RDWR | O_CLOEXEC, 0600);
    UT_ASSERT(lfd >= 0);
    UT_ASSERT_EQ_INT(flock(lfd, LOCK_EX | LOCK_NB), 0);
    env_inventory = @[make_display(0xbbbb, path, "KUY", "Kuycon G32X", true)];
    UT_ASSERT_EQ_INT(run_main_quiet(@[@"probe"]), 3);
    flock(lfd, LOCK_UN);
    close(lfd);

    UT_ASSERT_EQ_INT(run_main_quiet(@[@"probe"]), 0);

    /* open_display fails -> exit 3. */
    env.open_display_ok = false;
    UT_ASSERT_EQ_INT(run_main_quiet(@[@"probe"]), 3);
    env.open_display_ok = true;

    /* PM assertion failure on 1st and 2nd call -> exit 3, zero ISP writes, cleanup releases 1st. */
    env.pm_create_calls = 0; env.pm_release_calls = 0; env.writes = 0; env.pm_fail_on_call = 1;
    UT_ASSERT_EQ_INT(run_main_quiet(@[@"id"]), 3);
    UT_ASSERT_EQ_U64(env.writes, 0);

    env.pm_create_calls = 0; env.pm_release_calls = 0; env.writes = 0; env.pm_fail_on_call = 2;
    UT_ASSERT_EQ_INT(run_main_quiet(@[@"id"]), 3);
    UT_ASSERT_EQ_U64(env.pm_release_calls, 1);
    UT_ASSERT_EQ_U64(env.writes, 0);
    remove_dir(dir);
}

UTEST(main_flow, probe_and_recover_commands_end_to_end) {
    reset_env();
    NSString *dir = make_temp_dir();

    /* Normal probe (also exercises real sigaction setup) -> exit 0, JSON booleans are real CFBoolean. */
    test_skip_sigaction = false;
    NSString *p1 = [dir stringByAppendingPathComponent:@"probe1.json"];
    UT_ASSERT_EQ_INT(run_main_quiet(@[@"probe", @"--report", p1]), 0);
    signal(SIGINT, SIG_DFL); signal(SIGTERM, SIG_DFL); signal(SIGHUP, SIG_DFL);
    test_skip_sigaction = true;
    NSDictionary *r1 = read_json(p1);
    UT_ASSERT([r1[@"success"] isEqual:@YES]);
    UT_ASSERT([r1[@"isp_already_active"] isEqual:@NO]);
    UT_ASSERT(CFGetTypeID((__bridge CFTypeRef)r1[@"success"]) == CFBooleanGetTypeID());
    UT_ASSERT(CFGetTypeID((__bridge CFTypeRef)r1[@"isp_already_active"]) == CFBooleanGetTypeID());

    env.cancel_on_read = env.reads + 3;
    NSString *cancelled = [dir stringByAppendingPathComponent:@"cancelled-probe.json"];
    UT_ASSERT_EQ_INT(run_main_quiet(@[@"probe", @"--report", cancelled]), 130);
    NSDictionary *cancel_report = read_json(cancelled);
    UT_ASSERT([cancel_report[@"success"] isEqual:@NO]);
    UT_ASSERT_NULL(cancel_report[@"interrupted_during_cleanup"]);
    UT_ASSERT([cancel_report[@"reset_attempted"] isEqual:@NO]);
    reset_env();

    /* Probe I2C error -> exit 3. */
    env.probe_fails = true;
    UT_ASSERT_EQ_INT(run_main_quiet(@[@"probe"]), 3);
    env.probe_fails = false;

    /* Probe when ISP is already active. */
    env.regs[0x6f] = 0x92;
    NSString *p2 = [dir stringByAppendingPathComponent:@"probe2.json"];
    UT_ASSERT_EQ_INT(run_main_quiet(@[@"probe", @"--report", p2]), 0);
    UT_ASSERT([read_json(p2)[@"isp_already_active"] isEqual:@YES]);

    /* Recover when NOT in ISP -> exit 3, no reset. */
    reset_env();
    NSString *rec0 = [dir stringByAppendingPathComponent:@"rec0.json"];
    UT_ASSERT_EQ_INT(run_main_quiet(@[@"recover", @"--report", rec0]), 3);
    UT_ASSERT_EQ_U64(env.resets, 0);
    UT_ASSERT([read_json(rec0)[@"reset_attempted"] isEqual:@NO]);

    /* Recover when IN ISP + handle invalidates on reset -> reconnects & exits 0. */
    reset_env();
    env.regs[0x6f] = 0x92;
    env.invalidate_handle_on_reset = true;
    NSString *rec1 = [dir stringByAppendingPathComponent:@"rec1.json"];
    UT_ASSERT_EQ_INT(run_main_quiet(@[@"recover", @"--report", rec1]), 0);
    NSDictionary *rr1 = read_json(rec1);
    UT_ASSERT([rr1[@"success"] isEqual:@YES]);
    UT_ASSERT([rr1[@"entry_attempted"] isEqual:@NO]);
    UT_ASSERT([rr1[@"reset_confirmed"] isEqual:@YES]);
    UT_ASSERT_EQ_INT([rr1[@"service_reopens_after_reset"] intValue], 1);

    /* Recover interrupted during reset still succeeds (exit 0) if normal mode is confirmed. */
    reset_env();
    env.regs[0x6f] = 0x92;
    env.cancel_on_reset_write = true;
    NSString *rec_int = [dir stringByAppendingPathComponent:@"rec_int.json"];
    UT_ASSERT_EQ_INT(run_main_quiet(@[@"recover", @"--report", rec_int]), 0);
    NSDictionary *ri = read_json(rec_int);
    UT_ASSERT([ri[@"success"] isEqual:@YES]);
    UT_ASSERT([ri[@"reset_confirmed"] isEqual:@YES]);
    UT_ASSERT([ri[@"interrupted_during_cleanup"] isEqual:@YES]);

    /* Recover when stuck -> exit 7 and ONLY ONE reset (no double reset in @finally). */
    reset_env();
    env.regs[0x6f] = 0x92;
    env.reset_stuck = true;
    NSString *rec2 = [dir stringByAppendingPathComponent:@"rec2.json"];
    UT_ASSERT_EQ_INT(run_main_quiet(@[@"recover", @"--report", rec2]), 7);
    UT_ASSERT_EQ_U64(env.resets, 1);
    UT_ASSERT([read_json(rec2)[@"entry_attempted"] isEqual:@NO]);

    remove_dir(dir);
}

UTEST(main_flow, id_command_known_unknown_and_errors) {
    reset_env();
    NSString *dir = make_temp_dir();

    /* Known 2 MiB Macronix ID with reset reconnect. */
    env.invalidate_handle_on_reset = true;
    NSString *id1 = [dir stringByAppendingPathComponent:@"id1.json"];
    UT_ASSERT_EQ_INT(run_main_quiet(@[@"id", @"--report", id1]), 0);
    NSDictionary *j1 = read_json(id1);
    UT_ASSERT([j1[@"success"] isEqual:@YES]);
    UT_ASSERT([j1[@"capacity_known"] isEqual:@YES]);
    UT_ASSERT_STR_EQ([j1[@"jedec_id"] UTF8String], "c22015");
    UT_ASSERT_EQ_INT([j1[@"capacity_bytes"] intValue], 0x200000);
    UT_ASSERT([j1[@"reset_confirmed"] isEqual:@YES]);

    /* Unknown ID still succeeds in id command with capacity_known=false. */
    reset_env();
    env.id[0] = 0x1f; env.id[1] = 0x85; env.id[2] = 0x01;
    NSString *id2 = [dir stringByAppendingPathComponent:@"id2.json"];
    UT_ASSERT_EQ_INT(run_main_quiet(@[@"id", @"--report", id2]), 0);
    NSDictionary *j2 = read_json(id2);
    UT_ASSERT([j2[@"capacity_known"] isEqual:@NO]);
    UT_ASSERT(CFGetTypeID((__bridge CFTypeRef)j2[@"capacity_known"]) == CFBooleanGetTypeID());

    /* Enter failure -> exit 4, cleanup reset runs. */
    reset_env();
    env.enter_fails = true;
    UT_ASSERT_EQ_INT(run_main_quiet(@[@"id"]), 4);
    UT_ASSERT_EQ_U64(env.resets, 1);

    /* Identify failure -> exit 4, cleanup reset confirmed. */
    reset_env();
    env.identify_fails = true;
    UT_ASSERT_EQ_INT(run_main_quiet(@[@"id"]), 4);
    UT_ASSERT_EQ_U64(env.resets, 1);

    /* Existing trace file -> exit 6. */
    reset_env();
    NSString *tr = [dir stringByAppendingPathComponent:@"exists.jsonl"];
    [@"x" writeToFile:tr atomically:NO encoding:NSUTF8StringEncoding error:nil];
    UT_ASSERT_EQ_INT(run_main_quiet(@[@"id", @"--trace", tr]), 6);

    remove_dir(dir);
}

UTEST(main_flow, dump_full_verified_2mib_with_trace_and_reconnect) {
    reset_env();
    env.invalidate_handle_on_reset = true;
    NSString *dir = make_temp_dir();
    NSString *out = [dir stringByAppendingPathComponent:@"backup.bin"];
    NSString *tr = [dir stringByAppendingPathComponent:@"dump.trace.jsonl"];

    UT_ASSERT_EQ_INT(run_main_quiet(@[@"dump", @"--output", out, @"--chunk", @"256",
                                      @"--delay-us", @"0", @"--trace", tr]), 0);
    NSData *dumped = [NSData dataWithContentsOfFile:out];
    UT_ASSERT_NOT_NULL(dumped);
    UT_ASSERT_EQ_U64(dumped.length, 0x200000u);
    UT_ASSERT_MEM_EQ(dumped.bytes, env.flash, 0x200000u);
    UT_ASSERT(![[NSFileManager defaultManager] fileExistsAtPath:[out stringByAppendingString:@".partial"]]);

    NSDictionary *rep = read_json([out stringByAppendingString:@".json"]);
    UT_ASSERT([rep[@"success"] isEqual:@YES]);
    UT_ASSERT([rep[@"dump_verified"] isEqual:@YES]);
    UT_ASSERT([rep[@"two_full_reads_identical"] isEqual:@YES]);
    UT_ASSERT([rep[@"g32x_firmware_markers_found"] isEqual:@YES]);
    UT_ASSERT([rep[@"reset_confirmed"] isEqual:@YES]);
    UT_ASSERT_STR_EQ([rep[@"sha256"] UTF8String], [rep[@"verification_sha256"] UTF8String]);
    UT_ASSERT_EQ_INT([rep[@"service_reopens_after_reset"] intValue], 1);
    UT_ASSERT([[NSFileManager defaultManager] fileExistsAtPath:tr]);

    remove_dir(dir);
}

UTEST(main_flow, dump_detects_repeatable_fifo_corruption_beyond_the_sample) {
    for (NSString *chunk in @[@"128", @"64", @"1", @"3", @"256"]) {
        reset_env();
        env.block_fault_offset = chunk.intValue <= 3 ? env.flash_size - 1 : 0x12005;
        env.block_fault_len = chunk.intValue <= 3 ? 2u : (uint32_t)chunk.intValue;
        NSString *dir = make_temp_dir(), *out = [dir stringByAppendingPathComponent:@"backup.bin"];
        UT_ASSERT_EQ_INT(run_main_quiet(@[@"dump", @"--output", out, @"--chunk", chunk]), 5);
        NSDictionary *r = read_json([out stringByAppendingString:@".json"]);
        NSString *location = [NSString stringWithFormat:@"0x%06x", env.block_fault_offset];
        UT_ASSERT_STR_CONTAINS([r[@"error"] UTF8String], location.UTF8String);
        UT_ASSERT([r[@"single_byte_vs_block_read_verified"] boolValue]);
        UT_ASSERT(![r[@"dump_verified"] boolValue] && [r[@"reset_confirmed"] boolValue]);
        UT_ASSERT(![NSFileManager.defaultManager fileExistsAtPath:out]);
        remove_dir(dir);
    }
}

UTEST(main_flow, only_fast_capture_accepts_a_fault_shared_by_all_block_sizes) {
    NSString *dir = make_temp_dir();
    for (unsigned fast = 0; fast <= 1; ++fast) {
        reset_env();
        env.block_fault_offset = 0x12005;
        NSString *out = [dir stringByAppendingPathComponent:fast ? @"fast.bin" : @"strict.bin"];
        NSMutableArray *args = [@[@"--output", out] mutableCopy];
        if (fast) [args addObject:@"--fast"];
        UT_ASSERT_EQ_INT(run_main_quiet(args), fast ? 0 : 5);
        NSDictionary *r = read_json([out stringByAppendingString:@".json"]);
        UT_ASSERT([r[@"single_byte_vs_block_read_verified"] boolValue] && ![r[@"dump_verified"] boolValue]);
        UT_ASSERT([r[@"reset_confirmed"] boolValue]);
        NSData *dump = [NSData dataWithContentsOfFile:out];
        if (fast) {
            UT_ASSERT(dump.length == env.flash_size);
            UT_ASSERT_EQ_HEX(((const uint8_t *)dump.bytes)[env.block_fault_offset], env.flash[env.block_fault_offset] ^ 1);
            UT_ASSERT([r[@"dump_verified"] isEqual:@NO] && [r[@"two_full_reads_identical"] isEqual:@YES]);
            UT_ASSERT([r[@"backup_verification_method"] isEqual:@"two_block_sizes"]);
            UT_ASSERT([r[@"backup_read_chunks"] isEqual:(@[@128, @64])]);
            UT_ASSERT([r[@"sha256"] isEqual:r[@"verification_sha256"]]);
        } else {
            UT_ASSERT(!dump && [r[@"backup_verification_method"] isEqual:@"bytewise_and_block"]);
            UT_ASSERT([r[@"backup_read_chunks"] isEqual:(@[@128, @1])]);
            UT_ASSERT_STR_CONTAINS([r[@"error"] UTF8String], "0x012005");
        }
    }
    remove_dir(dir);
}

UTEST(main_flow, dump_checks_density_before_reading_the_array) {
    for (unsigned i = 0; i < 4; ++i) {
        reset_env();
        if (i == 0) env.sfdp[0x37] = 1; /* 4 MiB SFDP vs 2 MiB JEDEC */
        if (i == 1) memcpy(env.sfdp + 0x34, (uint8_t[]){24, 0, 0, 0x80}, 4);
        if (i == 2) memset(env.sfdp, 0xff, sizeof(env.sfdp));
        if (i == 3) env.sfdp[0] ^= 1; /* A damaged signature is not a blank response. */
        NSString *dir = make_temp_dir(), *out = [dir stringByAppendingPathComponent:@"backup.bin"];
        UT_ASSERT_EQ_INT(run_main_quiet(@[@"dump", @"--output", out]), i == 2 ? 0 : 4);
        NSDictionary *r = read_json([out stringByAppendingString:@".json"]);
        UT_ASSERT([r[@"dump_verified"] boolValue] == (i == 2));
        UT_ASSERT([NSFileManager.defaultManager fileExistsAtPath:out] == (i == 2));
        if (i != 2) {
            UT_ASSERT_STR_CONTAINS([r[@"error"] UTF8String], i == 3 ? "SFDP" : "density");
            UT_ASSERT(!r[@"pass1_bytes"] && ![NSFileManager.defaultManager fileExistsAtPath:[out stringByAppendingString:@".partial"]]);
        }
        remove_dir(dir);
    }
}

UTEST(main_flow, partial_sfdp_capture_preserves_known_capacity_evidence) {
    const uint32_t failures[] = {0, 0x30, 0x60, 0x60, 4, 14};
    for (unsigned i = 0; i < sizeof(failures) / sizeof(failures[0]); ++i) {
        reset_env();
        env.unreadable_sfdp_offset = failures[i];
        if (i >= 3) env.sfdp[0x37] = 1; /* The full header would expose a capacity conflict. */
        bool verified = i == 2; /* Only a complete, consistent BFPT establishes capacity. */
        NSString *dir = make_temp_dir(), *out = [dir stringByAppendingPathComponent:@"backup.bin"];
        UT_ASSERT_EQ_INT(run_main_quiet(@[@"dump", @"--output", out]), verified ? 0 : 4);
        NSDictionary *r = read_json([out stringByAppendingString:@".json"]);
        UT_ASSERT(r[@"sfdp_read_error"] && !r[@"sfdp_tables"]);
        UT_ASSERT([r[@"dump_verified"] boolValue] == verified);
        UT_ASSERT([NSFileManager.defaultManager fileExistsAtPath:out] == verified);
        UT_ASSERT([r[@"reset_confirmed"] boolValue]);
        if (!verified) UT_ASSERT(!r[@"pass1_bytes"]);
        if (i == 0 || i == 1 || i >= 4) {
            UT_ASSERT(!r[@"sfdp_supported"]);
            UT_ASSERT_STR_CONTAINS([r[@"error"] UTF8String], "I2C");
        }
        if (i == 2) {
            UT_ASSERT(r[@"sfdp_bfpt_hex"]);
            UT_ASSERT_EQ_U64([r[@"sfdp_density_bytes"] unsignedIntValue], env.flash_size);
        }
        remove_dir(dir);
    }
}

UTEST(main_flow, interrupt_during_bfpt_read_stops_before_array_read) {
    reset_env();
    env.cancel_sfdp_offset = 0x32;
    NSString *dir = make_temp_dir(), *out = [dir stringByAppendingPathComponent:@"cancelled.bin"];
    UT_ASSERT_EQ_INT(run_main_quiet(@[@"dump", @"--output", out]), 130);
    NSDictionary *r = read_json([out stringByAppendingString:@".json"]);
    UT_ASSERT_STR_CONTAINS([r[@"error"] UTF8String], "Interrupted while reading SFDP");
    UT_ASSERT(r[@"sfdp_read_error"] && !r[@"sfdp_supported"] && !r[@"pass1_bytes"]);
    UT_ASSERT([r[@"reset_confirmed"] boolValue] && ![NSFileManager.defaultManager fileExistsAtPath:out]);
    remove_dir(dir);
}

UTEST(main_flow, interrupt_after_publishing_a_verified_dump_preserves_success) {
    reset_env();
    test_renamex_np_fn = interrupt_after_dump_rename;
    NSString *dir = make_temp_dir(), *out = [dir stringByAppendingPathComponent:@"backup.bin"];
    UT_ASSERT_EQ_INT(run_main_quiet(@[@"dump", @"--output", out]), 0);
    NSDictionary *r = read_json([out stringByAppendingString:@".json"]);
    UT_ASSERT([r[@"success"] boolValue] && [r[@"dump_verified"] boolValue]);
    UT_ASSERT([r[@"reset_confirmed"] boolValue] && [r[@"interrupted_during_cleanup"] boolValue]);
    UT_ASSERT_NULL(r[@"error"]);
    UT_ASSERT([[NSData dataWithContentsOfFile:out] isEqualToData:[NSData dataWithBytes:env.flash length:env.flash_size]]);
    remove_dir(dir);
}

UTEST(main_flow, dump_error_and_cancellation_paths) {
    NSString *dir = make_temp_dir();

    /* 1. Flash < 2 MiB rejected -> exit 4. */
    reset_env();
    env.id[2] = 0x14; /* 1 MiB */
    NSString *out1 = [dir stringByAppendingPathComponent:@"small.bin"];
    UT_ASSERT_EQ_INT(run_main_quiet(@[@"dump", @"--output", out1]), 4);
    UT_ASSERT(![[NSFileManager defaultManager] fileExistsAtPath:out1]);

    /* 2. Single-byte vs block mismatch -> exit 5. */
    reset_env();
    env.mismatch_block_read = true;
    NSString *out2 = [dir stringByAppendingPathComponent:@"blk.bin"];
    UT_ASSERT_EQ_INT(run_main_quiet(@[@"dump", @"--output", out2]), 5);

    /* 3. Uniform first 256 bytes -> exit 5. */
    reset_env();
    memset(env.flash, 0xee, 256);
    NSString *out3 = [dir stringByAppendingPathComponent:@"uni.bin"];
    UT_ASSERT_EQ_INT(run_main_quiet(@[@"dump", @"--output", out3]), 5);

    /* 4. Pass 2 differs from Pass 1 -> exit 5, .partial retained. */
    reset_env();
    env.mismatch_pass2 = true;
    NSString *out4 = [dir stringByAppendingPathComponent:@"diff.bin"];
    UT_ASSERT_EQ_INT(run_main_quiet(@[@"dump", @"--output", out4, @"--chunk", @"256"]), 5);
    UT_ASSERT([[NSFileManager defaultManager] fileExistsAtPath:[out4 stringByAppendingString:@".partial"]]);

    /* 5. Missing firmware markers -> exit 5, .partial retained. */
    reset_env();
    memset(env.flash + 0x1000, 0x41, 11);
    NSString *out5 = [dir stringByAppendingPathComponent:@"nomark.bin"];
    UT_ASSERT_EQ_INT(run_main_quiet(@[@"dump", @"--output", out5, @"--chunk", @"256"]), 5);
    UT_ASSERT([read_json([out5 stringByAppendingString:@".json"])[@"g32x_firmware_markers_found"] isEqual:@NO]);
    UT_ASSERT([[NSFileManager defaultManager] fileExistsAtPath:[out5 stringByAppendingString:@".partial"]]);

    /* 6. Output or .partial already exists -> exit 6. */
    reset_env();
    NSString *out6 = [dir stringByAppendingPathComponent:@"exists.bin"];
    [@"keep" writeToFile:out6 atomically:NO encoding:NSUTF8StringEncoding error:nil];
    UT_ASSERT_EQ_INT(run_main_quiet(@[@"dump", @"--output", out6]), 6);

    reset_env();
    NSString *out6b = [dir stringByAppendingPathComponent:@"exists_p.bin"];
    [@"keep" writeToFile:[out6b stringByAppendingString:@".partial"] atomically:NO encoding:NSUTF8StringEncoding error:nil];
    UT_ASSERT_EQ_INT(run_main_quiet(@[@"dump", @"--output", out6b]), 6);

    /* 6c. Error during first-256-byte read check -> exit 5. */
    reset_env();
    env.regs[0x6c] = 0xff;
    NSString *out6c = [dir stringByAppendingPathComponent:@"first256err.bin"];
    UT_ASSERT_EQ_INT(run_main_quiet(@[@"dump", @"--output", out6c]), 5);

    /* 7. Ctrl+C during dump -> exit 130 + reset confirmed. */
    reset_env();
    env.cancel_during_pass1 = true;
    NSString *out7 = [dir stringByAppendingPathComponent:@"cancel.bin"];
    UT_ASSERT_EQ_INT(run_main_quiet(@[@"dump", @"--output", out7, @"--chunk", @"256"]), 130);
    UT_ASSERT([read_json([out7 stringByAppendingString:@".json"])[@"reset_confirmed"] isEqual:@YES]);

    /* 8. Ctrl+C during cleanup after dump already succeeded -> exit 0 + flag. */
    reset_env();
    env.cancel_on_reset_write = true;
    NSString *out8 = [dir stringByAppendingPathComponent:@"cancel_late.bin"];
    UT_ASSERT_EQ_INT(run_main_quiet(@[@"dump", @"--output", out8, @"--chunk", @"256"]), 0);
    NSDictionary *j8 = read_json([out8 stringByAppendingString:@".json"]);
    UT_ASSERT([j8[@"success"] isEqual:@YES]);
    UT_ASSERT([j8[@"interrupted_during_cleanup"] isEqual:@YES]);
    UT_ASSERT([j8[@"dump_verified"] isEqual:@YES]);

    /* 9. Reset stuck after verified dump -> exit 7, verified dump still published. */
    reset_env();
    env.reset_stuck = true;
    NSString *out9 = [dir stringByAppendingPathComponent:@"stuck_after.bin"];
    UT_ASSERT_EQ_INT(run_main_quiet(@[@"dump", @"--output", out9, @"--chunk", @"256"]), 7);
    NSDictionary *j9 = read_json([out9 stringByAppendingString:@".json"]);
    UT_ASSERT([j9[@"dump_verified"] isEqual:@YES]);
    UT_ASSERT_NOT_NULL(j9[@"cleanup_error"]);
    UT_ASSERT([[NSFileManager defaultManager] fileExistsAtPath:out9]);

    /* 10. Publish failure -> exit 6, .partial retained. */
    reset_env();
    test_renamex_np_fn = stub_renamex;
    fail_renamex_errno = EEXIST;
    NSString *out10 = [dir stringByAppendingPathComponent:@"pubfail.bin"];
    UT_ASSERT_EQ_INT(run_main_quiet(@[@"dump", @"--output", out10, @"--chunk", @"256"]), 6);
    UT_ASSERT([[NSFileManager defaultManager] fileExistsAtPath:[out10 stringByAppendingString:@".partial"]]);

    free(env.flash); env.flash = NULL;
    remove_dir(dir);
}

UTEST(paths, system_lock_root_is_independent_of_tmpdir) {
    NSString *fixture = test_lock_directory;
    NSString *original = NSProcessInfo.processInfo.environment[@"TMPDIR"];
    test_lock_directory = nil;
    setenv("TMPDIR", "/tmp/g32x-a", 1);
    NSString *a = shared_lock_directory();
    setenv("TMPDIR", "/tmp/g32x-b", 1);
    NSString *b = shared_lock_directory();
    if (original) setenv("TMPDIR", original.fileSystemRepresentation, 1);
    else unsetenv("TMPDIR");
    test_lock_directory = fixture;
    UT_ASSERT([a isEqualToString:@"/private/tmp"] && [b isEqualToString:a]);
}

static long unknown_case(const char *path, int option) { (void)path; (void)option; return -1; }

UTEST(paths, unknown_case_rules_reject_colliding_outputs_before_creation) {
    reset_env();
    NSString *dir = make_temp_dir();
    NSString *out = [dir stringByAppendingPathComponent:@"Backup.bin"];
    NSString *report = [dir stringByAppendingPathComponent:@"BACKUP.BIN"];
    test_case_sensitivity = unknown_case;
    int rc = run_main_quiet(@[@"dump", @"--output", out, @"--report", report]);
    test_case_sensitivity = NULL;
    UT_ASSERT_EQ_INT(rc, 2);
    UT_ASSERT_EQ_U64(env.writes, 0);
    UT_ASSERT_EQ_U64([[[NSFileManager defaultManager] contentsOfDirectoryAtPath:dir error:nil] count], 0);
    remove_dir(dir);
}

int main(int argc, const char *argv[]) { @autoreleasepool {
    NSString *fixture = NSProcessInfo.processInfo.environment[@"G32X_TEST_LOCK_DIR"];
    test_lock_directory = fixture ?: make_temp_dir();
    if (!test_lock_directory) return 1;
    int result;
    if (argc > 1 && strcmp(argv[1], "--cli") == 0) {
        reset_env();
        test_skip_sigaction = false;
        env_inventory = configure_cli_host(env_inventory);
        result = g32x_main(argc - 1, argv + 1);
    } else {
        result = utest_run(argc, argv);
    }
    free(env.flash);
    if (!fixture) remove_dir(test_lock_directory);
    return result;
}}
