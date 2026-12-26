#include "utest.h"
#include "../src/flash_main.m"
#include "g32x_sfdp_fixture.h"
#include "cli_host_faults.h"

typedef struct {
    uint8_t regs[256];
    uint8_t id[3];
    uint8_t sr1, sr2, sr3, scur;
    bool has_sfdp;
    uint8_t sfdp[256];
    uint8_t wp_gate, idx_hi, idx_lo;
    bool idx_bank_mode;
    uint8_t *mem;
    uint32_t capacity;
    uint8_t fifo[RTK_FLASH_PAGE_SIZE];
    size_t fifo_len;
    uint32_t cursor;
    bool dummy;
    uint64_t time_ms;
    unsigned reads, writes, erases, programs, resets, unlock_attempts, sfdp_scans;
    bool change_sfdp_after_backup;
    uint32_t block_fault_offset;
    uint32_t block_fault_len;
    uint32_t swap_pair_after_erase;
    bool load_api_ok, open_display_ok, invalidate_on_reset, reset_stuck;
    bool cancel_on_erase, stuck_fifo, corrupt_programmed_reads;
    uint64_t valid_token;
    bool reset_happened;
} FlashEnv;

static FlashEnv fenv;
static NSArray<NSDictionary *> *fenv_inv;
static NSArray<NSDictionary *> *fenv_inv_after;

static NSData *mk_edid(const char mfr[3], const char *name) {
    NSMutableData *d = [NSMutableData dataWithLength:256];
    uint8_t *p = d.mutableBytes;
    const uint8_t magic[] = {0, 255, 255, 255, 255, 255, 255, 0};
    memcpy(p, magic, 8);
    uint16_t v = (uint16_t)(((mfr[0] - 'A' + 1) << 10) |
                            ((mfr[1] - 'A' + 1) << 5) |
                            (mfr[2] - 'A' + 1));
    p[8] = (uint8_t)(v >> 8); p[9] = (uint8_t)(v & 0xff);
    p[10] = 0x26; p[11] = 0x32; /* Shared G32X fixture product 12838. */
    p[57] = 0xfc; memset(p + 59, ' ', 13);
    memcpy(p + 59, name, strlen(name));
    if (strlen(name) < 13) p[59 + strlen(name)] = '\n';
    p[126] = 1;
    for (size_t off = 0; off < 256; off += 128) {
        unsigned sum = 0;
        for (size_t j = 0; j < 127; ++j) sum += p[off + j];
        p[off + 127] = (uint8_t)((256 - (sum & 255)) & 255);
    }
    return d;
}

static NSDictionary *mk_disp(uint64_t rid, NSString *path) {
    NSMutableDictionary *d = [describe_edid(mk_edid("KUY", "Kuycon G32X")) mutableCopy];
    d[@"service_id"] = [NSString stringWithFormat:@"0x%llx", (unsigned long long)rid];
    d[@"registry_id"] = @(rid);
    d[@"registry_path"] = path;
    d[@"ioav_openable"] = @YES;
    d[@"edid_status"] = @"0x00000000";
    return d;
}

static uint64_t f_now(void *c) { (void)c; return fenv.time_ms; }
static void f_sleep(void *c, unsigned ms) { (void)c; fenv.time_ms += ms; }
static void f_usleep(useconds_t us) { (void)us; }
static bool f_load_api(void) { return fenv.load_api_ok; }
static NSArray<NSDictionary *> *f_displays(void) {
    return (fenv.reset_happened && fenv_inv_after) ? fenv_inv_after : (fenv_inv ?: @[]);
}
static CFTypeRef f_open_display(NSDictionary *d) {
    if (!fenv.open_display_ok) return NULL;
    uint64_t rid = [d[@"registry_id"] unsignedLongLongValue];
    fenv.valid_token = rid;
    return (CFTypeRef)CFRetain((__bridge CFTypeRef)@(rid));
}
static IOReturn f_pm_create(CFStringRef t, IOPMAssertionLevel l, CFStringRef n, IOPMAssertionID *o) {
    (void)t; (void)l; (void)n; *o = 42; return kIOReturnSuccess;
}
static IOReturn f_pm_release(IOPMAssertionID o) { (void)o; return kIOReturnSuccess; }

/* A fault affecting both directions hides the swapped bytes from block readback. */
static void swap_block_pair(uint32_t start, uint8_t *bytes, size_t length) {
    uint32_t pair = fenv.swap_pair_after_erase;
    if (!pair || !fenv.erases || start > pair || pair + 1 >= start + length) return;
    size_t i = pair - start;
    uint8_t first = bytes[i];
    bytes[i] = bytes[i + 1];
    bytes[i + 1] = first;
}

static IOReturn f_av_read(CFTypeRef svc, uint32_t addr, uint32_t reg, void *buf, uint32_t len) {
    (void)addr;
    ++fenv.reads; ++fenv.time_ms;
    if ([(__bridge NSNumber *)svc unsignedLongLongValue] != fenv.valid_token)
        return (IOReturn)0x10000003;
    uint8_t *out = buf;
    if (reg == 0x70) {
        if (fenv.stuck_fifo) { memset(out, 0xff, len); return kIOReturnSuccess; }
        uint32_t start = fenv.cursor;
        for (uint32_t i = 0; i < len; ++i) {
            if (fenv.dummy) { out[i] = 0xdd; fenv.dummy = false; }
            else {
                uint32_t offset = fenv.cursor % fenv.capacity;
                out[i] = fenv.mem[offset];
                if (fenv.block_fault_offset && offset == fenv.block_fault_offset &&
                    len > 1 && (!fenv.block_fault_len || len == fenv.block_fault_len)) out[i] ^= 1;
                if (fenv.corrupt_programmed_reads && fenv.programs && offset == 0x5005) out[i] ^= 1;
            }
            fenv.cursor = (fenv.cursor + 1u) & 0xffffffu;
        }
        swap_block_pair(start, out, len);
        return kIOReturnSuccess;
    }
    out[0] = fenv.regs[reg & 0xff];
    return kIOReturnSuccess;
}

static IOReturn f_av_write(CFTypeRef svc, uint32_t addr, uint32_t reg, void *buf, uint32_t len) {
    (void)addr;
    ++fenv.writes; ++fenv.time_ms;
    if ([(__bridge NSNumber *)svc unsignedLongLongValue] != fenv.valid_token)
        return (IOReturn)0x10000003;
    const uint8_t *p = buf;
    if (reg == 0x70) {
        if (len == 0 || len > RTK_FLASH_PAGE_SIZE) return kIOReturnBadArgument;
        memcpy(fenv.fifo, p, len);
        fenv.fifo_len = len;
        return kIOReturnSuccess;
    }
    uint8_t v = p[0];
    if (reg == 0x62) ++fenv.unlock_attempts;
    switch (reg) {
        case 0xf4:
            if (v == 0x9f) fenv.idx_bank_mode = true;
            else { fenv.idx_bank_mode = false; fenv.idx_lo = v; }
            return kIOReturnSuccess;
        case 0xf5:
            if (fenv.idx_bank_mode) fenv.idx_hi = v;
            else if (fenv.idx_hi == 0x22 && fenv.idx_lo == 0x3b) fenv.wp_gate = v;
            return kIOReturnSuccess;
        case 0x6f:
            if (v == 0x81) { fenv.regs[0x6f] = 0x92; return kIOReturnSuccess; }
            if ((v & 0xa0) == 0xa0) {
                uint32_t a = ((uint32_t)fenv.regs[0x64] << 16) |
                             ((uint32_t)fenv.regs[0x65] << 8) | fenv.regs[0x66];
                size_t n = (size_t)fenv.regs[0x71] + 1u;
                if (n != fenv.fifo_len || fenv.regs[0x6d] != 0x02) return kIOReturnError;
                if ((fenv.sr1 & 0x3c) == 0) {
                    swap_block_pair(a, fenv.fifo, n);
                    uint32_t base = a & ~0xffu, col = a & 0xffu;
                    for (size_t i = 0; i < n; ++i)
                        fenv.mem[(base | ((col + (uint32_t)i) & 0xffu)) % fenv.capacity] &= fenv.fifo[i];
                }
                ++fenv.programs;
                fenv.regs[0x6f] = (uint8_t)((v & ~0x20u) | 0x10u);
                return kIOReturnSuccess;
            }
            return kIOReturnUnsupported;
        case 0xee:
            ++fenv.resets;
            fenv.reset_happened = true;
            if (!fenv.reset_stuck) fenv.regs[0x6f] = 0x00;
            if (fenv.invalidate_on_reset) { fenv.valid_token = 0; return (IOReturn)0x10000003; }
            return kIOReturnSuccess;
        case 0x60:
            fenv.regs[0x60] = v;
            if (v & 0x01) {
                uint8_t op = fenv.regs[0x61];
                if (op == 0x9f) memcpy(&fenv.regs[0x67], fenv.id, 3);
                else if (op == 0x90) {
                    uint8_t dev = (uint8_t)(fenv.id[2] - 1u);
                    fenv.regs[0x67] = fenv.id[0]; fenv.regs[0x68] = dev; fenv.regs[0x69] = fenv.id[0];
                } else if (op == 0xab) {
                    uint8_t es = (uint8_t)(fenv.id[2] - 1u);
                    fenv.regs[0x67] = es; fenv.regs[0x68] = es; fenv.regs[0x69] = es;
                } else if (op == 0x2b) {
                    fenv.regs[0x67] = fenv.scur;
                } else if (op == 0x5a) {
                    uint32_t a = ((uint32_t)fenv.regs[0x64] << 16) |
                                 ((uint32_t)fenv.regs[0x65] << 8) | fenv.regs[0x66];
                    if (a == 0 && ++fenv.sfdp_scans == 2 && fenv.change_sfdp_after_backup)
                        fenv.sfdp[0x64] ^= 8u;
                    fenv.regs[0x67] = 0xff;
                    fenv.regs[0x68] = (fenv.has_sfdp && a < sizeof(fenv.sfdp)) ? fenv.sfdp[a] : 0xff;
                    fenv.regs[0x69] = (fenv.has_sfdp && a + 1u < sizeof(fenv.sfdp)) ? fenv.sfdp[a + 1u] : 0xff;
                } else if (op == 0x05) fenv.regs[0x67] = fenv.sr1;
                else if (op == 0x35) fenv.regs[0x67] = fenv.sr2;
                else if (op == 0x15) fenv.regs[0x67] = fenv.sr3;
                else if (op == 0x01 && fenv.wp_gate == 1) fenv.sr1 = fenv.regs[0x64];
                else if (op == 0x20) {
                    uint32_t a = ((uint32_t)fenv.regs[0x64] << 16) |
                                 ((uint32_t)fenv.regs[0x65] << 8) | fenv.regs[0x66];
                    if ((fenv.sr1 & 0x3c) == 0) memset(fenv.mem + a, 0xff, RTK_FLASH_SECTOR_SIZE);
                    ++fenv.erases;
                    if (fenv.cancel_on_erase) interrupted = 1;
                }
                fenv.regs[0x60] = (uint8_t)(v & ~0x01u);
            }
            return kIOReturnSuccess;
        case 0x64: case 0x65: case 0x66:
            fenv.regs[reg] = v;
            if (reg == 0x66) {
                fenv.cursor = ((uint32_t)fenv.regs[0x64] << 16) |
                              ((uint32_t)fenv.regs[0x65] << 8) | fenv.regs[0x66];
                fenv.dummy = true;
            }
            return kIOReturnSuccess;
        case 0x61: case 0x62: case 0x63: case 0x6a: case 0x6b: case 0x6c: case 0x6d: case 0x71:
            fenv.regs[reg] = v;
            return kIOReturnSuccess;
        default:
            return kIOReturnUnsupported;
    }
}

static void reset_fenv(void) {
    free(fenv.mem);
    fenv_inv = nil; fenv_inv_after = nil;
    memset(&fenv, 0, sizeof(fenv));
    interrupted = 0;
    fenv.load_api_ok = true;
    fenv.open_display_ok = true;
    fenv.capacity = 0x200000;
    fenv.id[0] = 0xc2; fenv.id[1] = 0x20; fenv.id[2] = 0x15;
    fenv.sr1 = 0xbc;
    fenv.scur = 0x00;
    memset(fenv.sfdp, 0xff, sizeof(fenv.sfdp));
    fenv.regs[0x6c] = 0x45;
    fenv.mem = malloc(fenv.capacity);
    for (uint32_t i = 0; i < fenv.capacity; ++i)
        fenv.mem[i] = (uint8_t)((i * 29u) ^ (i >> 8) ^ (i >> 16) ^ 0x33u);
    memcpy(fenv.mem + 0x1000, "Kuycon G32X", 11);
    memcpy(fenv.mem + 0x2000, "RTD2738", 7);
    memset(fenv.mem + 0x1ab000, 0xaa, 4096); /* live user settings in bank 1A */
    memset(fenv.mem + 0x1d0000, 0xbb, 4096); /* live calibration in bank 1D */

    NSString *path = @"IOService:/dcpext0/DCPAVServiceProxy";
    fenv_inv = @[mk_disp(0x100026affULL, path)];
    fenv_inv_after = @[mk_disp(0x100026bd3ULL, path)];

    test_load_api_fn = f_load_api;
    test_displays_fn = f_displays;
    test_open_display_fn = f_open_display;
    test_now_ms_fn = f_now;
    test_sleep_ms_fn = f_sleep;
    test_usleep_fn = f_usleep;
    test_pm_create_fn = f_pm_create;
    test_pm_release_fn = f_pm_release;
    test_skip_sigaction = true;
    av_read = f_av_read;
    av_write = f_av_write;
}

static NSString *mk_tmp(void) {
    char t[] = "/tmp/g32x-ftest-XXXXXX";
    char *d = mkdtemp(t);
    return d ? [NSString stringWithUTF8String:d] : nil;
}
static void rm_dir(NSString *d) {
    if (d) [[NSFileManager defaultManager] removeItemAtPath:d error:nil];
}
static NSDictionary *load_json(NSString *p) {
    NSData *d = [NSData dataWithContentsOfFile:p];
    return d ? [NSJSONSerialization JSONObjectWithData:d options:0 error:nil] : nil;
}
static int run_flash_quiet(NSArray<NSString *> *args) {
    int count = (int)args.count + 1;
    const char **argv = calloc((size_t)count, sizeof(char *));
    argv[0] = "g32x-flash";
    for (NSUInteger i = 0; i < args.count; ++i) argv[i + 1] = args[i].UTF8String;
    fflush(stdout); fflush(stderr);
    int si = dup(STDIN_FILENO), so = dup(STDOUT_FILENO), se = dup(STDERR_FILENO);
    int dn = open("/dev/null", O_RDWR);
    dup2(dn, STDIN_FILENO); dup2(dn, STDOUT_FILENO); dup2(dn, STDERR_FILENO); close(dn);
    int rc = g32x_flash_main(count, argv);
    fflush(stdout); fflush(stderr);
    dup2(so, STDOUT_FILENO); dup2(se, STDERR_FILENO);
    dup2(si, STDIN_FILENO); close(si);
    close(so); close(se); free(argv);
    return rc;
}

static NSString *write_fw_file(NSString *dir, NSString *name, const uint8_t *base,
                               size_t len, bool patch_code, bool include_markers) {
    NSMutableData *fw = [NSMutableData dataWithBytes:base length:len];
    uint8_t *p = fw.mutableBytes;
    if (patch_code) {
        memset(p + 0x5000, 0x5c, 4096); /* 1 changed code sector */
        memset(p + 0x6000, 0x6d, 4096); /* 2nd changed code sector */
        memset(p + 0x1ab000, 0xff, 4096); /* factory FF in bank 1A */
        memset(p + 0x1d0000, 0xcc, 4096); /* new bank 1D */
    }
    if (!include_markers) memset(p + 0x1000, 0x00, 11);
    NSString *path = [dir stringByAppendingPathComponent:name];
    [fw writeToFile:path atomically:NO];
    return path;
}

UTEST(flash_cli, rejects_missing_confirm_octal_and_bad_ranges) {
    reset_fenv();
    NSString *dir = mk_tmp();
    NSString *fw = write_fw_file(dir, @"fw.bin", fenv.mem, fenv.capacity, true, true);
    NSString *bak = [dir stringByAppendingPathComponent:@"bak.bin"];

    /* Unattended or offline updates must not start implicitly. */
    UT_ASSERT_EQ_INT(run_flash_quiet(@[@"flash", @"--image", fw, @"--backup", bak]), 2);
    UT_ASSERT_EQ_INT(run_flash_quiet(@[@"flash", @"--image", fw, @"--from-dump", bak, @"--confirm-flash"]), 2);
    /* Octal-like invalid digits or out-of-range chunks rejected. */
    UT_ASSERT_EQ_INT(run_flash_quiet(@[@"flash", @"--chip-model", @"MX25L1605D", @"--image", fw, @"--backup", bak, @"--confirm-flash", @"--write-chunk", @"0"]), 2);
    UT_ASSERT_EQ_INT(run_flash_quiet(@[@"flash", @"--chip-model", @"MX25L1605D", @"--image", fw, @"--backup", bak, @"--confirm-flash", @"--write-chunk", @"257"]), 2);
    UT_ASSERT_EQ_INT(run_flash_quiet(@[@"flash", @"--chip-model", @"MX25L1605D", @"--image", fw, @"--backup", bak, @"--confirm-flash", @"--preserve-range", @"0x1001:0x1000"]), 2);
    /* Missing markers rejected unless --allow-missing-markers. */
    NSString *nomark = write_fw_file(dir, @"nomark.bin", fenv.mem, fenv.capacity, true, false);
    UT_ASSERT_EQ_INT(run_flash_quiet(@[@"plan", @"--image", nomark]), 2);
    /* Tilde rejected. */
    UT_ASSERT_EQ_INT(run_flash_quiet(@[@"flash", @"--image", fw, @"--backup", @"~", @"--confirm-flash"]), 2);
    /* Zero I2C writes occurred. */
    UT_ASSERT_EQ_U64(fenv.writes, 0u);
    rm_dir(dir);
}

UTEST(flash_cli, invalid_preserves_fail_before_discovery_or_output_creation) {
    reset_fenv();
    NSString *dir = mk_tmp();
    NSString *image = write_fw_file(dir, @"candidate.bin", fenv.mem, fenv.capacity, true, true);
    NSString *backup = [dir stringByAppendingPathComponent:@"backup.bin"];
    NSString *report = [dir stringByAppendingPathComponent:@"plan.json"];
    fenv.load_api_ok = false;
    for (NSString *range in @[@"0x200000:4096", @"0x1ff000:8192"]) {
        UT_ASSERT_EQ_INT(run_flash_quiet(@[image, @"--backup", backup, @"--confirm-flash",
                                          @"--preserve-range", @"0:4096", @"--preserve-range", range]), 2);
        UT_ASSERT_EQ_INT(run_flash_quiet(@[@"plan", image, @"--report", report, @"--preserve-range", range]), 2);
    }
    UT_ASSERT(!fenv.reads && !fenv.writes && !fenv.resets);
    UT_ASSERT_EQ_U64([NSFileManager.defaultManager contentsOfDirectoryAtPath:dir error:nil].count, 1);
    rm_dir(dir);
}

UTEST(flash_identity, service_filter_cannot_override_the_edid_model) {
    for (unsigned wrong_product = 0; wrong_product <= 1; ++wrong_product) {
        reset_fenv();
        NSMutableDictionary *display = [fenv_inv.firstObject mutableCopy];
        if (wrong_product) display[@"product_id"] = @17777;
        else display[@"name"] = @"Kuycon G32X2";
        fenv_inv = @[display];
        UT_ASSERT_EQ_INT(run_flash_quiet(@[@"status", @"--service", display[@"service_id"]]), 3);
        UT_ASSERT_EQ_INT(run_flash_quiet(@[@"recover"]), 3);
        UT_ASSERT(!fenv.reads && !fenv.writes && !fenv.resets);
    }
}

UTEST(flash_flow, status_and_offline_and_live_plan_never_modify_flash) {
    reset_fenv();
    NSString *dir = mk_tmp();
    NSString *fw = write_fw_file(dir, @"fw.bin", fenv.mem, fenv.capacity, true, true);
    NSString *dump = write_fw_file(dir, @"cur.bin", fenv.mem, fenv.capacity, false, true);

    /* 1. Status command reads SR1=0xBC, REMS/RES/SCUR, SFDP=none, and resets cleanly. */
    NSString *st_json = [dir stringByAppendingPathComponent:@"status.json"];
    UT_ASSERT_EQ_INT(run_flash_quiet(@[@"status", @"--report", st_json]), 0);
    NSDictionary *sr = load_json(st_json);
    UT_ASSERT([sr[@"success"] isEqual:@YES]);
    UT_ASSERT_EQ_INT([sr[@"status_sr1"] intValue], 0xbc);
    UT_ASSERT([sr[@"rems_id"] isEqualToString:@"c214"]);
    UT_ASSERT([sr[@"res_id"] isEqualToString:@"14"]);
    UT_ASSERT_EQ_INT([sr[@"scur"] intValue], 0x00);
    UT_ASSERT([sr[@"sfdp_supported"] isEqual:@NO]);
    UT_ASSERT_EQ_U64(fenv.erases, 0u);

    /* 1b. Status command with JESD216 SFDP table decodes density and 4 KiB 0x20 opcode. */
    reset_fenv();
    fenv.has_sfdp = true;
    const uint8_t sfdp_hdr[24] = {
        'S', 'F', 'D', 'P', 0x00, 0x01, 0x01, 0xff,
        0x00, 0x00, 0x01, 0x09, 0x30, 0x00, 0x00, 0xff,
        0xc2, 0x00, 0x01, 0x04, 0x60, 0x00, 0x00, 0xff
    };
    const uint8_t sfdp_bfpt[36] = {
        0xe5, 0x20, 0xf1, 0xff, 0xff, 0xff, 0xff, 0x00,
        0x44, 0xeb, 0x08, 0x6b, 0x08, 0x3b, 0x04, 0xbb,
        0xfe, 0xff, 0xff, 0xff, 0xff, 0xff, 0x00, 0x00,
        0xff, 0xff, 0x40, 0xeb, 0x0c, 0x20, 0x10, 0xd8,
        0x00, 0xff, 0x00, 0xff
    };
    const uint8_t sfdp_mxic[16] = {
        0x00, 0x36, 0x00, 0x27, 0xf6, 0x4f, 0xff, 0xff,
        0x21, 0xfe, 0xdc, 0xff, 0xff, 0xff, 0xff, 0xff
    };
    memcpy(fenv.sfdp, sfdp_hdr, sizeof(sfdp_hdr));
    memcpy(fenv.sfdp + 0x30, sfdp_bfpt, sizeof(sfdp_bfpt));
    memcpy(fenv.sfdp + 0x60, sfdp_mxic, sizeof(sfdp_mxic));
    NSString *st_sfdp = [dir stringByAppendingPathComponent:@"status_sfdp.json"];
    UT_ASSERT_EQ_INT(run_flash_quiet(@[@"status", @"--report", st_sfdp]), 0);
    NSDictionary *sr2 = load_json(st_sfdp);
    UT_ASSERT([sr2[@"success"] isEqual:@YES]);
    UT_ASSERT([sr2[@"sfdp_supported"] isEqual:@YES]);
    UT_ASSERT([sr2[@"sfdp_revision"] isEqualToString:@"1.0"]);
    UT_ASSERT_EQ_INT([sr2[@"sfdp_header_count"] intValue], 2);
    UT_ASSERT_EQ_INT([sr2[@"sfdp_density_bytes"] intValue], 0x200000);
    UT_ASSERT([sr2[@"sfdp_4k_opcode_20_confirmed"] isEqual:@YES]);
    UT_ASSERT_EQ_U64([(NSString *)sr2[@"sfdp_bfpt_hex"] length], 72u);
    UT_ASSERT_EQ_U64([(NSArray *)sr2[@"sfdp_erase_types"] count], 2u);
    UT_ASSERT([sr2[@"sfdp_erase_types"][0][@"opcode"] isEqualToString:@"0x20"]);
    UT_ASSERT_EQ_INT([sr2[@"sfdp_erase_types"][0][@"size_bytes"] intValue], 4096);
    NSArray *tables = sr2[@"sfdp_tables"];
    UT_ASSERT_EQ_U64(tables.count, 2u);
    UT_ASSERT([tables[0][@"id"] isEqualToString:@"0x00"]);
    UT_ASSERT([tables[1][@"id"] isEqualToString:@"0xc2"]);
    UT_ASSERT_EQ_INT([tables[1][@"offset"] intValue], 0x60);
    UT_ASSERT_EQ_INT([tables[1][@"dwords"] intValue], 4);
    UT_ASSERT([tables[1][@"data_hex"] isEqualToString:@"00360027f64fffff21fedcffffffffff"]);
    UT_ASSERT_EQ_U64(fenv.erases, 0u);
    UT_ASSERT_EQ_U64(fenv.programs, 0u);

    /* 1c. Status command prints SR2 and SR3 on stdout and JSON when present. */
    reset_fenv();
    fenv.id[0] = 0xef; fenv.id[1] = 0x40; fenv.id[2] = 0x15;
    fenv.sr1 = 0x1c; fenv.sr2 = 0x42; fenv.sr3 = 0x64;
    NSString *st_wb = [dir stringByAppendingPathComponent:@"status_wb.json"];
    NSString *st_out = [dir stringByAppendingPathComponent:@"status_wb.txt"];
    int saved_out = dup(STDOUT_FILENO), cap_fd = open(st_out.fileSystemRepresentation, O_CREAT | O_TRUNC | O_RDWR, 0600);
    UT_ASSERT(cap_fd >= 0);
    dup2(cap_fd, STDOUT_FILENO);
    const char *wb_argv[] = {"g32x-flash", "status", "--chip-model", "W25Q16JV-IQ", "--report", st_wb.fileSystemRepresentation};
    int wb_rc = g32x_flash_main(6, wb_argv);
    fflush(stdout);
    dup2(saved_out, STDOUT_FILENO); close(saved_out); close(cap_fd);
    UT_ASSERT_EQ_INT(wb_rc, 0);
    NSString *wb_text = [NSString stringWithContentsOfFile:st_out encoding:NSUTF8StringEncoding error:nil];
    UT_ASSERT_STR_CONTAINS(wb_text.UTF8String, "SR1=1C, SR2=42, SR3=64");
    NSDictionary *sr_wb = load_json(st_wb);
    UT_ASSERT_EQ_INT([sr_wb[@"status_sr2"] intValue], 0x42);
    UT_ASSERT_EQ_INT([sr_wb[@"status_sr3"] intValue], 0x64);
    UT_ASSERT([sr_wb[@"wps_individual_locks"] isEqual:@YES]);
    reset_fenv();

    /* 2. Offline plan (default preserves bank 1A, plus custom preserve bank 1D -> only 2 sectors). */
    NSString *p_off = [dir stringByAppendingPathComponent:@"plan_off.json"];
    UT_ASSERT_EQ_INT(run_flash_quiet(@[@"plan", @"--image", fw, @"--from-dump", dump,
                                       @"--preserve-range", @"0x1d0000:0x10000", @"--report", p_off]), 0);
    NSDictionary *po = load_json(p_off);
    UT_ASSERT([po[@"offline_plan"] isEqual:@YES]);
    UT_ASSERT_EQ_INT([po[@"sectors_changed"] intValue], 2);

    /* 3. Live plan without --overwrite-settings preserves 1A -> 3 changed sectors (0x5000, 0x6000, 0x1d0000). */
    reset_fenv();
    NSString *p_live = [dir stringByAppendingPathComponent:@"plan_live.json"];
    UT_ASSERT_EQ_INT(run_flash_quiet(@[@"plan", @"--image", fw, @"--read-chunk", @"256",
                                       @"--delay-us", @"0", @"--report", p_live]), 0);
    NSDictionary *pl = load_json(p_live);
    UT_ASSERT([pl[@"flash_modified"] isEqual:@NO]);
    UT_ASSERT_EQ_INT([pl[@"sectors_changed"] intValue], 3);
    UT_ASSERT([po[@"image_sum32"] isEqual:pl[@"image_sum32"]]);
    UT_ASSERT([po[@"bank_comparison"][@"raw_differing_bytes"] isEqual:pl[@"bank_comparison"][@"raw_differing_bytes"]]);
    UT_ASSERT_EQ_INT([po[@"bank_comparison"][@"preserved_differing_bytes"] intValue], 8192);
    UT_ASSERT_EQ_INT([pl[@"bank_comparison"][@"preserved_differing_bytes"] intValue], 4096);
    UT_ASSERT_EQ_U64(fenv.erases, 0u);
    UT_ASSERT_EQ_U64(fenv.programs, 0u);

    rm_dir(dir);
}

UTEST(flash_flow, full_guarded_flash_with_backup_preserve_verify_and_reconnect) {
    reset_fenv();
    fenv.invalidate_on_reset = true;
    NSString *dir = mk_tmp();
    NSData *original = [NSData dataWithBytes:fenv.mem length:fenv.capacity];
    NSString *fw = write_fw_file(dir, @"fw.bin", fenv.mem, fenv.capacity, true, true);
    NSString *bak = [dir stringByAppendingPathComponent:@"pre-backup.bin"];
    NSString *tr = [dir stringByAppendingPathComponent:@"flash.trace.jsonl"];

    UT_ASSERT_EQ_INT(run_flash_quiet(@[@"flash", @"--chip-model", @"MX25L1605D", @"--image", fw, @"--backup", bak,
                                       @"--confirm-flash", @"--read-chunk", @"256",
                                       @"--write-chunk", @"128", @"--delay-us", @"0",
                                       @"--preserve-range", @"0x1d0000:0x10000",
                                       @"--trace", tr]), 0);

    /* Verify backup equals pre-flash monitor image. */
    NSData *saved_bak = [NSData dataWithContentsOfFile:bak];
    UT_ASSERT_NOT_NULL(saved_bak);
    UT_ASSERT_EQ_U64(saved_bak.length, 0x200000u);
    UT_ASSERT_MEM_EQ(saved_bak.bytes, original.bytes, 0x200000u);

    /* Verify simulated NOR flash has new code sectors AND preserved 1A + 1D! */
    UT_ASSERT_EQ_HEX(fenv.mem[0x5000], 0x5c);
    UT_ASSERT_EQ_HEX(fenv.mem[0x6000], 0x6d);
    UT_ASSERT_EQ_HEX(fenv.mem[0x1ab000], 0xaa); /* bank 1A preserved */
    UT_ASSERT_EQ_HEX(fenv.mem[0x1d0000], 0xbb); /* bank 1D preserved */
    UT_ASSERT_EQ_HEX(fenv.sr1, 0xbc); /* SR1 restored */
    UT_ASSERT_EQ_U64(fenv.erases, 2u);

    NSDictionary *rep = load_json([bak stringByAppendingString:@".flash.json"]);
    UT_ASSERT([rep[@"success"] isEqual:@YES]);
    UT_ASSERT([rep[@"backup_verified"] isEqual:@YES]);
    UT_ASSERT([rep[@"flash_modified"] isEqual:@YES]);
    UT_ASSERT([rep[@"final_verify_matched"] isEqual:@YES]);
    UT_ASSERT([rep[@"protection_restored"] isEqual:@YES]);
    UT_ASSERT([rep[@"reset_confirmed"] isEqual:@YES]);
    UT_ASSERT_EQ_INT([rep[@"bank_comparison"][@"preserved_differing_bytes"] intValue], 8192);
    UT_ASSERT_EQ_INT([rep[@"bank_comparison"][@"banks"][0x1a][@"raw_differing_bytes"] intValue], 4096);
    UT_ASSERT_EQ_INT([rep[@"bank_comparison"][@"banks"][0x1a][@"effective_differing_bytes"] intValue], 0);
    UT_ASSERT_EQ_INT([rep[@"sectors_erased"] intValue], 2);
    UT_ASSERT_EQ_INT([rep[@"sectors_verified"] intValue], 2);
    UT_ASSERT_EQ_INT([rep[@"service_reopens_after_reset"] intValue], 1);

    /* Re-flashing the exact same image touches 0 sectors! */
    fenv.erases = 0; fenv.programs = 0; fenv.reset_happened = false;
    NSString *bak2 = [dir stringByAppendingPathComponent:@"pre-backup2.bin"];
    UT_ASSERT_EQ_INT(run_flash_quiet(@[@"flash", @"--chip-model", @"MX25L1605D", @"--image", fw, @"--backup", bak2,
                                       @"--confirm-flash", @"--read-chunk", @"256",
                                       @"--delay-us", @"0",
                                       @"--preserve-range", @"0x1d0000:0x10000"]), 0);
    UT_ASSERT_EQ_U64(fenv.erases, 0u);
    UT_ASSERT_EQ_U64(fenv.programs, 0u);
    UT_ASSERT([load_json([bak2 stringByAppendingString:@".flash.json"])[@"flash_modified"] isEqual:@NO]);

    /* Ctrl+C during flashing stops cleanly after 1st sector, re-protects & resets -> exit 130. */
    reset_fenv();
    fenv.cancel_on_erase = true;
    NSString *bak3 = [dir stringByAppendingPathComponent:@"pre-backup3.bin"];
    UT_ASSERT_EQ_INT(run_flash_quiet(@[@"flash", @"--chip-model", @"MX25L1605D", @"--image", fw, @"--backup", bak3,
                                       @"--confirm-flash", @"--read-chunk", @"256",
                                       @"--write-chunk", @"128", @"--delay-us", @"0"]), 130);
    UT_ASSERT_EQ_HEX(fenv.sr1, 0xbc); /* protection restored even on Ctrl+C! */
    UT_ASSERT_EQ_U64(fenv.erases, 2u); /* forward and rollback */
    UT_ASSERT_MEM_EQ(fenv.mem, original.bytes, fenv.capacity);
    UT_ASSERT([load_json([bak3 stringByAppendingString:@".flash.json"])[@"backup_restored_verified"] boolValue]);
    UT_ASSERT([load_json([bak3 stringByAppendingString:@".flash.json"])[@"reset_confirmed"] isEqual:@YES]);

    /* Additional command & error paths: list, recover (not ISP / in ISP / stuck),
     * --overwrite-settings, unknown chip, existing backup, reset stuck after flash. */
    reset_fenv();
    UT_ASSERT_EQ_INT(run_flash_quiet(@[@"list"]), 0);
    fenv.load_api_ok = false;
    UT_ASSERT_EQ_INT(run_flash_quiet(@[@"list"]), 3);
    fenv.load_api_ok = true;

    UT_ASSERT_EQ_INT(run_flash_quiet(@[@"recover"]), 3); /* not in ISP */
    fenv.regs[0x6f] = 0x92;
    UT_ASSERT_EQ_INT(run_flash_quiet(@[@"recover"]), 0);
    reset_fenv();
    fenv.regs[0x6f] = 0x92; fenv.reset_stuck = true;
    UT_ASSERT_EQ_INT(run_flash_quiet(@[@"recover"]), 7);

    /* Unknown chip rejected with exit 4 before status/write. */
    reset_fenv();
    fenv.id[0] = 0x1f; fenv.id[1] = 0x85; fenv.id[2] = 0x01;
    UT_ASSERT_EQ_INT(run_flash_quiet(@[@"status"]), 4);

    /* Existing backup file rejected with exit 6 before ISP entry. */
    reset_fenv();
    NSString *bak_exists = [dir stringByAppendingPathComponent:@"exists.bin"];
    [@"x" writeToFile:bak_exists atomically:NO encoding:NSUTF8StringEncoding error:nil];
    UT_ASSERT_EQ_INT(run_flash_quiet(@[@"flash", @"--chip-model", @"MX25L1605D", @"--image", fw, @"--backup", bak_exists, @"--confirm-flash"]), 6);
    UT_ASSERT_EQ_U64(fenv.writes, 0u);

    /* --overwrite-settings updates bank 1A too; reset stuck exits 7 while final verify matched. */
    reset_fenv();
    fenv.reset_stuck = true;
    NSString *bak4 = [dir stringByAppendingPathComponent:@"pre-backup4.bin"];
    UT_ASSERT_EQ_INT(run_flash_quiet(@[@"flash", @"--chip-model", @"MX25L1605D", @"--image", fw, @"--backup", bak4,
                                       @"--confirm-flash", @"--overwrite-settings",
                                       @"--read-chunk", @"256", @"--write-chunk", @"256",
                                       @"--delay-us", @"0"]), 7);
    UT_ASSERT_EQ_HEX(fenv.mem[0x1ab000], 0xff); /* bank 1A overwritten as requested */
    NSDictionary *rep4 = load_json([bak4 stringByAppendingString:@".flash.json"]);
    UT_ASSERT([rep4[@"final_verify_matched"] isEqual:@YES]);
    UT_ASSERT_NOT_NULL(rep4[@"cleanup_error"]);

    /* Exercise stop_signal and real timer/sleep helpers. */
    stop_signal(SIGINT);
    UT_ASSERT(was_cancelled(NULL));
    interrupted = 0;
    test_now_ms_fn = NULL; test_sleep_ms_fn = NULL; test_usleep_fn = NULL;
    uint64_t t0 = milliseconds(NULL);
    sleep_ms(NULL, 1);
    delay_micros(1);
    UT_ASSERT(milliseconds(NULL) >= t0);

    rm_dir(dir);
}

UTEST(flash_backup, implausible_reads_never_publish_or_erase) {
    for (unsigned stuck = 0; stuck < 2; ++stuck) {
        reset_fenv();
        NSString *dir = mk_tmp(), *bak = [dir stringByAppendingPathComponent:@"backup.bin"];
        NSString *fw = write_fw_file(dir, @"fw.bin", fenv.mem, fenv.capacity, true, true);
        if (stuck) fenv.stuck_fifo = true;
        else memset(fenv.mem + 0x1000, 0, 11); /* varied, repeatable, wrong image */
        UT_ASSERT_EQ_INT(run_flash_quiet(@[@"flash", @"--image", fw, @"--backup", bak,
                   @"--chip-model", @"MX25L1605D", @"--confirm-flash"]), 5);
        UT_ASSERT(![[NSFileManager defaultManager] fileExistsAtPath:bak]);
        UT_ASSERT(![[NSFileManager defaultManager] fileExistsAtPath:[bak stringByAppendingString:@".partial"]]);
        UT_ASSERT(![load_json([bak stringByAppendingString:@".flash.json"])[@"backup_verified"] boolValue]);
        UT_ASSERT_EQ_U64(fenv.erases, 0);
        UT_ASSERT_EQ_HEX(fenv.sr1, 0xbc);
        rm_dir(dir);
    }
}

UTEST(flash_flow, live_plan_rejects_a_block_fault_past_the_sample) {
    for (NSString *chunk in @[@"1", @"128"]) {
        reset_fenv();
        NSString *dir = mk_tmp(), *report = [dir stringByAppendingPathComponent:@"plan.json"];
        NSString *image = write_fw_file(dir, @"same.bin", fenv.mem, fenv.capacity, false, true);
        fenv.block_fault_offset = 0x12005;
        UT_ASSERT_EQ_INT(run_flash_quiet(@[@"plan", image, @"--read-chunk", chunk, @"--report", report]), 5);
        NSDictionary *r = load_json(report);
        UT_ASSERT_STR_CONTAINS([r[@"error"] UTF8String], "0x012005");
        UT_ASSERT(!r[@"sectors_changed"] && !r[@"erase_offsets"] && !r[@"bank_comparison"]);
        UT_ASSERT([r[@"reset_confirmed"] boolValue] && !fenv.unlock_attempts && !fenv.erases && !fenv.programs);
        rm_dir(dir);
    }
}

UTEST(flash_backup, deterministic_block_fault_cannot_become_a_rollback_source) {
    for (NSString *chunk in @[@"1", @"3", @"64", @"128", @"256"]) {
        reset_fenv();
        fenv.block_fault_offset = chunk.intValue <= 3 ? fenv.capacity - 1 : 0x12005;
        fenv.block_fault_len = chunk.intValue <= 3 ? 2u : (uint32_t)chunk.intValue;
        NSString *dir = mk_tmp(), *bak = [dir stringByAppendingPathComponent:@"backup.bin"];
        NSString *fw = write_fw_file(dir, @"fw.bin", fenv.mem, fenv.capacity, true, true);
        UT_ASSERT_EQ_INT(run_flash_quiet(@[fw, @"--backup", bak, @"--confirm-flash", @"--read-chunk", chunk,
                                            @"--chip-model", @"MX25L1605D"]), 5);
        NSDictionary *r = load_json([bak stringByAppendingString:@".flash.json"]);
        UT_ASSERT_STR_CONTAINS([r[@"error"] UTF8String], "pre-flash reads");
        UT_ASSERT(![r[@"backup_verified"] boolValue] && ![NSFileManager.defaultManager fileExistsAtPath:bak]);
        UT_ASSERT(!fenv.unlock_attempts && !fenv.erases && !fenv.programs);
        rm_dir(dir);
    }
}

UTEST(flash_backup, common_block_fault_cannot_make_a_candidate_appear_installed) {
    reset_fenv();
    fenv.block_fault_offset = 0x12005;
    NSString *dir = mk_tmp(), *bak = [dir stringByAppendingPathComponent:@"backup.bin"];
    NSString *fw = [dir stringByAppendingPathComponent:@"candidate.bin"];
    NSMutableData *candidate = [NSMutableData dataWithBytes:fenv.mem length:fenv.capacity];
    ((uint8_t *)candidate.mutableBytes)[fenv.block_fault_offset] ^= 1;
    UT_ASSERT([candidate writeToFile:fw atomically:NO]);
    UT_ASSERT_EQ_INT(run_flash_quiet(@[fw, @"--backup", bak, @"--confirm-flash", @"--chip-model", @"MX25L1605D"]), 5);
    NSDictionary *r = load_json([bak stringByAppendingString:@".flash.json"]);
    UT_ASSERT_STR_CONTAINS([r[@"error"] UTF8String], "pre-flash reads");
    UT_ASSERT([r[@"backup_verification_method"] isEqual:@"bytewise_and_block"]);
    UT_ASSERT([r[@"backup_read_chunks"] isEqual:(@[@128, @1])]);
    UT_ASSERT(![r[@"backup_verified"] boolValue] && ![r[@"final_verify_matched"] boolValue]);
    UT_ASSERT(![r[@"rollback_attempted"] boolValue] && !r[@"recovery_guards"]);
    UT_ASSERT(![NSFileManager.defaultManager fileExistsAtPath:bak]);
    UT_ASSERT(!fenv.unlock_attempts && !fenv.erases && !fenv.programs);
    rm_dir(dir);
}

UTEST(flash_backup, conflicting_or_invalid_density_blocks_even_an_identical_image) {
    for (unsigned i = 0; i < 3; ++i) {
        reset_fenv();
        fenv.has_sfdp = true;
        load_g32x_sfdp(fenv.sfdp);
        if (i == 0) fenv.sfdp[0x37] = 1;
        else memcpy(fenv.sfdp + 0x34, (uint8_t[]){24, 0, 0, 0x80}, 4);
        NSString *dir = mk_tmp(), *bak = [dir stringByAppendingPathComponent:@"backup.bin"];
        NSString *fw = write_fw_file(dir, @"fw.bin", fenv.mem, fenv.capacity, false, true);
        NSMutableArray *args = [@[fw, @"--backup", bak, @"--confirm-flash"] mutableCopy];
        if (i == 2) [args addObjectsFromArray:@[@"--chip-model", @"MX25V1606F"]];
        UT_ASSERT_EQ_INT(run_flash_quiet(args), 4);
        NSDictionary *r = load_json([bak stringByAppendingString:@".flash.json"]);
        UT_ASSERT_STR_CONTAINS([r[@"error"] UTF8String], "density");
        UT_ASSERT(![r[@"backup_verified"] boolValue] && ![r[@"final_verify_matched"] boolValue]);
        UT_ASSERT(![NSFileManager.defaultManager fileExistsAtPath:bak] && !fenv.unlock_attempts && !fenv.erases);
        rm_dir(dir);
    }
}

UTEST(flash_flow, independent_readback_catches_symmetric_write_and_rollback_faults) {
    for (unsigned corrupt_rollback = 0; corrupt_rollback <= 1; ++corrupt_rollback) {
        reset_fenv();
        const uint32_t pair = 0x12004;
        fenv.swap_pair_after_erase = pair;
        fenv.mem[pair] = 0xaa;
        fenv.mem[pair + 1] = corrupt_rollback ? 0xbb : 0xaa;
        NSString *dir = mk_tmp(), *backup = [dir stringByAppendingPathComponent:@"backup.bin"];
        NSString *image = [dir stringByAppendingPathComponent:@"candidate.bin"];
        NSMutableData *candidate = [NSMutableData dataWithBytes:fenv.mem length:fenv.capacity];
        uint8_t *bytes = candidate.mutableBytes;
        bytes[pair] = 0x12;
        bytes[pair + 1] = 0x34;
        UT_ASSERT([candidate writeToFile:image atomically:NO]);
        int rc = run_flash_quiet(@[image, @"--confirm-flash", @"--chip-model", @"MX25L1605D", @"--backup", backup]);
        UT_ASSERT_EQ_INT(rc, corrupt_rollback ? 7 : 5);
        NSDictionary *r = load_json([backup stringByAppendingString:@".flash.json"]);
        UT_ASSERT([r[@"backup_verified"] boolValue] && [r[@"rollback_attempted"] boolValue]);
        UT_ASSERT(![r[@"final_verify_matched"] boolValue] && !r[@"final_readback_sha256"]);
        UT_ASSERT_EQ_U64([r[@"sectors_verified"] unsignedIntValue], 1); /* Block check passed. */
        UT_ASSERT_STR_CONTAINS([r[@"error"] UTF8String], "0x012004");
        UT_ASSERT_EQ_U64(fenv.erases, 2);
        UT_ASSERT_EQ_INT([r[@"backup_restored_verified"] boolValue], !corrupt_rollback);
        UT_ASSERT_EQ_INT([r[@"image_unverified"] boolValue], corrupt_rollback);
        UT_ASSERT_EQ_INT(fenv.resets, !corrupt_rollback);
        if (corrupt_rollback) {
            UT_ASSERT_STR_CONTAINS([r[@"rollback_error"] UTF8String], "0x012004");
            UT_ASSERT_EQ_HEX(fenv.mem[pair], 0xbb);
            UT_ASSERT_EQ_U64([r[@"recovery_guards"] count], 2);
            for (NSString *path in r[@"recovery_guards"]) UT_ASSERT_EQ_INT(unlink(path.fileSystemRepresentation), 0);
        } else {
            UT_ASSERT_MEM_EQ(fenv.mem, [NSData dataWithContentsOfFile:backup].bytes, fenv.capacity);
            UT_ASSERT(!r[@"recovery_guards"]);
        }
        rm_dir(dir);
    }
}

UTEST(flash_flow, persistent_readback_failure_holds_isp_and_blocks_later_recover) {
    reset_fenv();
    NSString *dir = mk_tmp(), *bak = [dir stringByAppendingPathComponent:@"backup.bin"];
    NSString *fw = write_fw_file(dir, @"fw.bin", fenv.mem, fenv.capacity, true, true);
    fenv.corrupt_programmed_reads = true;
    UT_ASSERT_EQ_INT(run_flash_quiet(@[@"flash", @"--image", fw, @"--backup", bak,
            @"--chip-model", @"MX25L1605D", @"--confirm-flash"]), 7);
    NSDictionary *rep = load_json([bak stringByAppendingString:@".flash.json"]);
    UT_ASSERT([rep[@"rollback_attempted"] boolValue] && [rep[@"image_unverified"] boolValue]);
    UT_ASSERT(![rep[@"backup_restored_verified"] boolValue] && ![rep[@"reset_attempted"] boolValue]);
    UT_ASSERT([rep[@"protection_restored"] boolValue]);
    UT_ASSERT_EQ_U64([rep[@"rollback_mismatched_units"] unsignedIntValue], 1);
    UT_ASSERT_EQ_U64([rep[@"rollback_first_mismatch_unit"] unsignedIntValue], 0x5000);
    NSArray *guards = rep[@"recovery_guards"];
    UT_ASSERT_EQ_U64(guards.count, 2);
    for (NSString *path in guards) UT_ASSERT([[NSFileManager defaultManager] fileExistsAtPath:path]);
    unsigned writes = fenv.writes;
    UT_ASSERT_EQ_INT(run_flash_quiet(@[@"recover"]), 3);
    UT_ASSERT_EQ_U64(fenv.writes, writes);
    UT_ASSERT_EQ_U64(fenv.resets, 0);
    for (NSString *path in guards) UT_ASSERT_EQ_INT(unlink(path.fileSystemRepresentation), 0);
    rm_dir(dir);
}

UTEST(flash_flow, failed_report_publication_preserves_rollback_diagnostics) {
    reset_fenv();
    NSString *dir = mk_tmp(), *bak = [dir stringByAppendingPathComponent:@"backup.bin"];
    NSString *fw = write_fw_file(dir, @"candidate.bin", fenv.mem, fenv.capacity, true, true);
    NSString *report = [bak stringByAppendingString:@".flash.json"];
    fenv.corrupt_programmed_reads = true;
    test_report_fsync_fn = fail_second_report_sync;
    int rc = run_flash_quiet(@[fw, @"--backup", bak, @"--chip-model", @"MX25L1605D", @"--confirm-flash"]);
    test_report_fsync_fn = NULL;
    UT_ASSERT_EQ_INT(rc, 7);
    UT_ASSERT(![NSFileManager.defaultManager fileExistsAtPath:report]);
    NSDictionary *r = load_json([report stringByAppendingString:@".partial"]);
    UT_ASSERT([r[@"operation_exit_code"] isEqual:@7] && [r[@"exit_code"] isEqual:@7] && [r[@"success"] isEqual:@NO]);
    UT_ASSERT(r[@"report_error"] && r[@"cleanup_error"] && [r[@"image_unverified"] boolValue]);
    UT_ASSERT([r[@"backup_sha256"] isEqual:sha_data([NSData dataWithContentsOfFile:bak])]);
    NSArray *guards = r[@"recovery_guards"];
    UT_ASSERT_EQ_U64(guards.count, 2);
    for (NSString *guard in guards) UT_ASSERT_EQ_INT(unlink(guard.fileSystemRepresentation), 0);
    rm_dir(dir);
}

UTEST(flash_identity, mismatched_marking_and_foreign_image_are_rejected) {
    reset_fenv();
    NSString *dir = mk_tmp(), *bak = [dir stringByAppendingPathComponent:@"backup.bin"];
    NSString *fw = write_fw_file(dir, @"fw.bin", fenv.mem, fenv.capacity, true, true);
    NSString *unknown = [dir stringByAppendingPathComponent:@"unknown.bin"];
    UT_ASSERT_EQ_INT(run_flash_quiet(@[@"flash", @"--image", fw, @"--backup", unknown, @"--confirm-flash"]), 4);
    UT_ASSERT_EQ_U64(fenv.unlock_attempts, 0);
    UT_ASSERT_EQ_U64(fenv.erases, 0);
    UT_ASSERT_EQ_INT(run_flash_quiet(@[@"flash", @"--image", fw, @"--backup", bak,
            @"--chip-model", @"W25Q16DV", @"--confirm-flash"]), 4);
    UT_ASSERT_EQ_U64(fenv.erases, 0);
    NSData *original = [NSData dataWithContentsOfFile:fw];
    NSMutableData *g32p = [original mutableCopy];
    memcpy((uint8_t *)g32p.mutableBytes + 0x1000, "Kuycon G32P", 11);
    UT_ASSERT([g32p writeToFile:fw atomically:YES]);
    unsigned writes = fenv.writes;
    UT_ASSERT_EQ_INT(run_flash_quiet(@[@"flash", @"--image", fw, @"--backup", bak,
            @"--chip-model", @"MX25L1605D", @"--confirm-flash"]), 2);
    UT_ASSERT_EQ_INT(run_flash_quiet(@[@"flash", @"--image", fw, @"--backup", bak,
            @"--chip-model", @"MX25L1605D", @"--allow-missing-markers", @"--confirm-flash"]), 2);
    UT_ASSERT_EQ_U64(fenv.writes, writes);
    rm_dir(dir);
}

UTEST(flash_flow, automatic_protocol_and_contradictory_tables) {
    NSString *dir = mk_tmp();
    for (unsigned scenario = 0; scenario < 6; ++scenario) {
        reset_fenv();
        fenv.has_sfdp = true;
        load_g32x_sfdp(fenv.sfdp);
        fenv.scur = 0xff;
        fenv.change_sfdp_after_backup = scenario == 5;
        if (scenario == 1) fenv.sfdp[0x63] = 0x27; /* same BFPT, different vendor data */
        if (scenario == 2) fenv.sfdp[0x4e] = 0x10; /* different erase map */
        if (scenario == 3) fenv.sfdp[0x36] = 0x7f; /* inconsistent density */
        NSString *fw = write_fw_file(dir, @"candidate.bin", fenv.mem, fenv.capacity, true, true);
        NSString *bak = [dir stringByAppendingPathComponent:[NSString stringWithFormat:@"b%u.bin", scenario]];
        NSMutableArray *args = [@[fw, @"--backup", bak, @"--confirm-flash"] mutableCopy];
        if (scenario == 4) [args addObjectsFromArray:@[@"--chip-model", @"MX25L1605D"]];
        int result = run_flash_quiet(args);
        NSDictionary *report = load_json([bak stringByAppendingString:@".flash.json"]);
        if (scenario == 0) {
            UT_ASSERT_EQ_INT(result, 0);
            UT_ASSERT([report[@"profile_source"] isEqual:@"live_sfdp"]);
            UT_ASSERT(!report[@"marked_chip_model"]);
            UT_ASSERT([report[@"backup_verified"] boolValue] && [report[@"final_verify_matched"] boolValue]);
            UT_ASSERT([report[@"protection_restored"] boolValue] && [report[@"reset_confirmed"] boolValue]);
            UT_ASSERT_EQ_INT([report[@"erase_unit_bytes"] intValue], 4096);
            UT_ASSERT_EQ_U64(fenv.erases, 3);
        } else {
            UT_ASSERT_EQ_INT(result, 4);
            UT_ASSERT_EQ_U64(fenv.unlock_attempts, 0);
            UT_ASSERT_EQ_U64(fenv.erases, 0);
            UT_ASSERT_EQ_U64(fenv.programs, 0);
        }
    }
    rm_dir(dir);
}

UTEST(flash_flow, matching_image_needs_no_write_profile) {
    reset_fenv();
    NSString *dir = mk_tmp();
    NSString *fw = write_fw_file(dir, @"current.bin", fenv.mem, fenv.capacity, false, true);
    NSString *bak = [dir stringByAppendingPathComponent:@"backup.bin"];
    UT_ASSERT_EQ_INT(run_flash_quiet(@[fw, @"--backup", bak, @"--confirm-flash"]), 0);
    NSDictionary *report = load_json([bak stringByAppendingString:@".flash.json"]);
    UT_ASSERT(!report[@"write_profile"] && [report[@"backup_verified"] boolValue]);
    UT_ASSERT([report[@"final_verify_matched"] boolValue] && ![report[@"flash_modified"] boolValue]);
    UT_ASSERT_EQ_U64(fenv.erases, 0);
    UT_ASSERT_EQ_U64(fenv.unlock_attempts, 0);
    rm_dir(dir);
}

static long unknown_case(const char *path, int option) { (void)path; (void)option; return -1; }

UTEST(paths, unknown_case_rules_reject_colliding_outputs_before_creation) {
    reset_fenv();
    NSString *dir = mk_tmp();
    NSString *fw = write_fw_file(dir, @"image.bin", fenv.mem, fenv.capacity, true, true);
    NSString *out = [dir stringByAppendingPathComponent:@"Backup.bin"];
    NSString *report = [dir stringByAppendingPathComponent:@"BACKUP.BIN"];
    test_case_sensitivity = unknown_case;
    int rc = run_flash_quiet(@[@"flash", @"--image", fw, @"--backup", out, @"--report", report,
                               @"--chip-model", @"MX25L1605D", @"--confirm-flash"]);
    test_case_sensitivity = NULL;
    UT_ASSERT_EQ_INT(rc, 2);
    UT_ASSERT_EQ_U64(fenv.writes, 0);
    UT_ASSERT_EQ_U64([[[NSFileManager defaultManager] contentsOfDirectoryAtPath:dir error:nil] count], 1);
    rm_dir(dir);
}

int main(int argc, const char *argv[]) { @autoreleasepool {
    NSString *fixture = NSProcessInfo.processInfo.environment[@"G32X_TEST_LOCK_DIR"];
    test_lock_directory = fixture ?: mk_tmp();
    if (!test_lock_directory) return 1;
    int rc;
    if (argc > 1 && !strcmp(argv[1], "--cli")) {
        reset_fenv();
        test_skip_sigaction = false;
        fenv.has_sfdp = true;
        load_g32x_sfdp(fenv.sfdp);
        fenv.scur = 0xff;
        fenv_inv = configure_cli_host(fenv_inv);
        rc = g32x_flash_main(argc - 1, argv + 1);
    } else rc = utest_run(argc, argv);
    free(fenv.mem);
    if (!fixture) rm_dir(test_lock_directory);
    return rc;
}}
