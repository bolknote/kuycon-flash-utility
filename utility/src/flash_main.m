#define G32X_ALLOW_FIFO_WRITE 1
#include "rtk_flash.h"
#include "ioav_host.h"

#define MAX_PRESERVE_RANGES 32
#define G32X_BANK_SIZE 0x10000u
#define G32X_SETTINGS_BANK_OFFSET 0x1a0000u

static uint32_t sum32_data(NSData *data) {
    const uint8_t *p = data.bytes;
    size_t length = data.length;
    uint32_t sum = 0;
    for (size_t i = 0; i < length; ++i) sum += p[i];
    return sum;
}

typedef struct { uint8_t *buf; uint32_t capacity, done; } MemSink;
static int mem_sink(void *ctx, uint32_t offset, const uint8_t *data, size_t len) {
    MemSink *m = ctx;
    if (offset != m->done || len > m->capacity - m->done) return -1;
    memcpy(m->buf + offset, data, len);
    m->done += (uint32_t)len;
    return 0;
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

static bool same_sfdp_table(const RtkSfdpTable *a, const RtkSfdpTable *b) {
    return !memcmp(a->raw_header, b->raw_header, sizeof(a->raw_header)) &&
           a->raw_data_len == b->raw_data_len && !memcmp(a->raw_data, b->raw_data, a->raw_data_len);
}

static bool is_json_bool(id value) {
    return value && CFGetTypeID((__bridge CFTypeRef)value) == CFBooleanGetTypeID();
}

static bool json_bool_is(id value, bool expected) {
    return is_json_bool(value) && [value boolValue] == expected;
}

static bool json_uint_is(id value, unsigned long long expected) {
    return [value isKindOfClass:NSNumber.class] && !is_json_bool(value) &&
           [value isEqual:@(expected)];
}

/* Older reports contain just the header and BFPT, or no SFDP capture at all. */
static bool read_saved_sfdp(NSDictionary *metadata, uint32_t capacity, RtkSfdpInfo *sf) {
    id supported = metadata[@"sfdp_supported"];
    NSString *header_hex = metadata[@"sfdp_header_hex"];
    NSString *bfpt_hex = metadata[@"sfdp_bfpt_hex"];
    NSArray *tables = metadata[@"sfdp_tables"];
    id header_count = metadata[@"sfdp_header_count"];
    if (!supported && !header_hex && !bfpt_hex && !tables && !header_count) return false;
    if (!is_json_bool(supported))
        @throw @"Invalid saved SFDP support flag.";

    uint8_t header[16];
    memset(header, 0xff, sizeof(header));
    if ((header_hex || json_bool_is(supported, true)) && !read_hex(header_hex, header, sizeof(header)))
        @throw @"Invalid saved SFDP header.";
    if (json_bool_is(supported, false)) {
        if (bfpt_hex || tables || !rtk_sfdp_header_is_blank(header) ||
            rtk_flash_parse_sfdp(header, NULL, 0, sf))
            @throw @"Saved SFDP support flag conflicts with the supplied tables or header.";
    } else {
        uint8_t bfpt[sizeof(sf->raw_bfpt)];
        size_t length = MIN((size_t)header[11] * 4u, sizeof(bfpt));
        if (!length || !read_hex(bfpt_hex, bfpt, length) ||
            rtk_flash_parse_sfdp(header, bfpt, length, sf) || !sf->supported || sf->raw_bfpt_len != length)
            @throw @"Saved SFDP table is invalid or conflicts with the dump capacity.";
        const char *density_error = rtk_sfdp_capacity_error(sf, capacity);
        if (density_error) @throw [NSString stringWithUTF8String:density_error];
    }
    if (header_count && (!json_uint_is(header_count, sf->header_count) ||
                         CFNumberIsFloatType((__bridge CFNumberRef)header_count)))
        @throw @"Invalid saved SFDP header count.";
    if (!tables) return true;
    if (![tables isKindOfClass:NSArray.class] || tables.count != MIN(sf->header_count, RTK_SFDP_MAX_TABLES))
        @throw @"Invalid saved SFDP parameter table count.";

    for (NSUInteger i = 0; i < tables.count; ++i) {
        NSDictionary *entry = tables[i];
        uint8_t ph[8];
        RtkSfdpTable t;
        if (![entry isKindOfClass:NSDictionary.class] || !read_hex(entry[@"header_hex"], ph, sizeof(ph)) ||
            !rtk_sfdp_parse_table_header(ph, &t) || !t.dwords)
            @throw @"Invalid saved SFDP parameter header.";
        t.raw_data_len = MIN((size_t)t.dwords * 4u, sizeof(t.raw_data));
        if (!read_hex(entry[@"data_hex"], t.raw_data, t.raw_data_len))
            @throw @"Invalid or incomplete saved SFDP parameter data.";
        if (i == 0 && !same_sfdp_table(&sf->tables[0], &t))
            @throw @"Saved SFDP differs between the BFPT and the first parameter table.";
        sf->tables[i] = t;
    }
    sf->table_count = tables.count;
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
            ![manifest[writer ? @"backup_sha256" : @"sha256"] isEqual:hash] ||
            !json_uint_is(manifest[@"capacity_bytes"], capacity))
            @throw @"The adjacent backup report does not match the supplied dump.";
        bool verified = json_bool_is(manifest[writer ? @"backup_verified" : @"dump_verified"], true);
        if (!verified) {
            /* A completed fast capture is suitable for an offline comparison. */
            if (writer || !json_bool_is(manifest[@"dump_verified"], false) ||
                ![manifest[@"backup_verification_method"] isEqual:@"two_block_sizes"] ||
                !json_bool_is(manifest[@"two_full_reads_identical"], true) ||
                !json_bool_is(manifest[@"g32x_firmware_markers_found"], true) ||
                ![manifest[@"verification_sha256"] isEqual:hash] ||
                ![manifest[@"dump_file"] isKindOfClass:NSString.class] || ![manifest[@"dump_file"] length])
                @throw @"The adjacent backup report does not describe a completed capture.";
            print_cli_text(STDERR_FILENO, @"Planning from a fast capture. The full dump has no bytewise verification.\n");
            check_interrupted();
        }
        report[@"source_dump_verified"] = @(verified);
        break;
    }
    NSDictionary *status = status_path ? read_report(status_path) : nil;
    if (status && (![status[@"command"] isEqual:@"status"] || !json_bool_is(status[@"success"], true) ||
                   !json_uint_is(status[@"capacity_bytes"], capacity)))
        @throw @"Expected a successful status report of matching capacity.";
    NSDictionary *metadata = status ?: manifest;
    uint8_t id_bytes[3];
    if (metadata && (!read_hex(metadata[@"jedec_id"], id_bytes, sizeof(id_bytes)) ||
                     rtk_flash_classify(id_bytes, NULL) != capacity ||
                     (marked && memcmp(marked->jedec, id_bytes, sizeof(id_bytes)))))
        @throw @"Reported JEDEC ID conflicts with the dump capacity or marked chip.";
    if (status) {
        report[@"status_metadata_consistent"] = @NO;
        if (manifest) {
            id md = manifest[@"display"], sd = status[@"display"];
            uint8_t backup_edid[32], status_edid[32], backup_id[3];
            if (![md isKindOfClass:NSDictionary.class] || ![sd isKindOfClass:NSDictionary.class] ||
                !read_hex(md[@"edid_sha256"], backup_edid, sizeof(backup_edid)) ||
                !read_hex(sd[@"edid_sha256"], status_edid, sizeof(status_edid)) ||
                memcmp(backup_edid, status_edid, sizeof(backup_edid)) ||
                !read_hex(manifest[@"jedec_id"], backup_id, sizeof(backup_id)) ||
                memcmp(backup_id, id_bytes, sizeof(backup_id)))
                @throw @"Status report identity differs from the verified dump report.";
            NSString *backup_port = md[@"registry_path"], *status_port = sd[@"registry_path"];
            if ((backup_port && ![backup_port isKindOfClass:NSString.class]) ||
                (status_port && ![status_port isKindOfClass:NSString.class]) ||
                (backup_port.length && status_port.length && ![backup_port isEqual:status_port]))
                @throw @"Status report connector differs from the verified dump report.";
        }
    }

    RtkSfdpInfo backup_sf, status_sf;
    bool have_backup = read_saved_sfdp(manifest, capacity, &backup_sf);
    bool have_status = read_saved_sfdp(status, capacity, &status_sf);
    if (have_backup && have_status) {
        if (backup_sf.supported != status_sf.supported ||
            (manifest[@"sfdp_header_hex"] && status[@"sfdp_header_hex"] &&
             memcmp(backup_sf.raw_header, status_sf.raw_header, sizeof(backup_sf.raw_header))))
            @throw @"Status report SFDP differs from the verified dump report.";
        for (size_t i = 0; i < MIN(backup_sf.table_count, status_sf.table_count); ++i)
            if (!same_sfdp_table(&backup_sf.tables[i], &status_sf.tables[i]))
                @throw @"Status report SFDP differs from the verified dump report.";
    }

    /* Identical G32Xs can share EDID and JEDEC, even on a reused connector.
     * The sidecar's full-array hash binds its geometry to these dump bytes.
     * A separate status capture can expose conflicts but cannot supply that binding. */
    if (status && manifest) report[@"status_metadata_consistent"] = @YES;
    if (marked && ((have_backup && rtk_flash_check_marking(marked, &backup_sf, capacity) == RTK_MARKING_CONFLICT) ||
                   (have_status && rtk_flash_check_marking(marked, &status_sf, capacity) == RTK_MARKING_CONFLICT)))
        @throw @"Marked profile conflicts with the saved SFDP.";
    if (have_backup) {
        uint32_t unit = rtk_sfdp_uniform_erase20(&backup_sf, capacity);
        if (unit) {
            report[@"geometry_source"] = @"backup_report";
            return unit;
        }
    }
    if (status && !marked)
        print_cli_text(STDERR_FILENO, @"The separate status capture cannot establish erase geometry for this dump.\n");
    if (marked) report[@"geometry_source"] = @"marking";
    return marked ? marked->erase_size : 0;
}

static NSString *report_bank_comparison(NSMutableDictionary *report, NSData *current,
                                        NSData *image, NSData *target) {
    const uint8_t *old = current.bytes, *raw = image.bytes, *merged = target.bytes;
    uint32_t capacity = (uint32_t)current.length;
    uint32_t raw_total = 0, effective_total = 0, matching_banks = 0;
    NSMutableArray *banks = [NSMutableArray array];
    NSMutableString *details = [NSMutableString string];
    for (uint32_t offset = 0; offset < capacity; offset += G32X_BANK_SIZE) {
        check_interrupted();
        uint32_t length = MIN(G32X_BANK_SIZE, capacity - offset);
        uint32_t raw_count = 0, effective_count = 0;
        for (uint32_t i = offset; i < offset + length; ++i) {
            raw_count += old[i] != raw[i];
            effective_count += old[i] != merged[i];
        }
        uint32_t bank = offset / G32X_BANK_SIZE;
        uint32_t kept = raw_count - effective_count;
        [banks addObject:@{@"bank": @(bank), @"length_bytes": @(length),
                           @"raw_differing_bytes": @(raw_count), @"preserved_differing_bytes": @(kept),
                           @"effective_differing_bytes": @(effective_count)}];
        raw_total += raw_count;
        effective_total += effective_count;
        if (raw_count) {
            [details appendFormat:@"  Bank 0x%02X  %u differing %s, %u preserved, %u after preservation.\n",
                                  bank, raw_count, raw_count == 1 ? "byte" : "bytes", kept, effective_count];
        } else {
            ++matching_banks;
        }
    }
    report[@"bank_comparison"] = @{@"bank_size_bytes": @(G32X_BANK_SIZE), @"banks": banks,
                                   @"raw_differing_bytes": @(raw_total),
                                   @"preserved_differing_bytes": @(raw_total - effective_total),
                                   @"effective_differing_bytes": @(effective_total)};
    return [NSString stringWithFormat:@"Raw image matches %u of %zu banks. "
            @"%u differing %s, %u preserved, %u after preservation.\n%@",
            matching_banks, (size_t)banks.count, raw_total, raw_total == 1 ? "byte" : "bytes",
            raw_total - effective_total, effective_total, details];
}

static uint32_t report_plan(NSMutableDictionary *report, NSData *current, NSData *image,
                            NSData *target, uint32_t unit, NSString **summary) {
    uint32_t capacity = (uint32_t)current.length;
    uint32_t small = rtk_flash_count_changed_sectors(current.bytes, target.bytes, capacity);
    report[@"sectors_changed"] = @(small);
    report[@"sectors_total"] = @(capacity / RTK_FLASH_SECTOR_SIZE);
    NSString *comparison = report_bank_comparison(report, current, image, target);
    NSMutableString *text = [NSMutableString stringWithFormat:@"RCDTool Big Bin CheckSum(0x) %@\n%@",
                             report[@"rcdtool_big_bin_checksum"], comparison];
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
        [text appendFormat:@"Planned erase: %u units of %u bytes, %u bytes total.\n", count, unit, count * unit];
    } else {
        uint32_t large = rtk_flash_count_units(current.bytes, target.bytes, capacity, RTK_FLASH_LARGE_SECTOR);
        report[@"erase_bytes_if_4k"] = @(small * RTK_FLASH_SECTOR_SIZE);
        if (capacity % RTK_FLASH_LARGE_SECTOR == 0) {
            report[@"erase_bytes_if_64k"] = @(large * RTK_FLASH_LARGE_SECTOR);
            [text appendFormat:@"Erase geometry unknown: %u bytes with 4 KiB units, %u bytes with 64 KiB units.\n",
                               small * RTK_FLASH_SECTOR_SIZE, large * RTK_FLASH_LARGE_SECTOR];
        }
        if (!small) report[@"erase_bytes_planned"] = @0;
    }
    *summary = text;
    return small;
}

static bool read_confirmation(void) {
    return run_console_io(false, ^bool {
        char reply[sizeof("yes\n")] = {0};
        size_t used = 0;
        while (used < sizeof(reply) - 1 && !interrupted) {
            ssize_t n = read(STDIN_FILENO, reply + used, 1);
            if (n < 0 && retry_console_io(STDIN_FILENO, POLLIN)) continue;
            if (n != 1) break;
            if (reply[used++] == '\n') break;
        }
        return !strcasecmp(reply, "y\n") || !strcasecmp(reply, "yes\n");
    });
}

static void flash_progress_cb(void *ctx, uint32_t sector, uint32_t done, uint32_t total) {
    const RtkFlashProfile *profile = ctx;
    print_cli_text(STDERR_FILENO, [NSString stringWithFormat:@"Verified erase unit at 0x%06X (%u / %u)\n",
                                   sector * profile->erase_size, done, total]);
}

static void usage(FILE *out) {
    fputs("g32x-flash 0.1 — Kuycon G32X SPI NOR flasher (macOS 13+, Intel and Apple Silicon)\n"
          "\n"
          "  g32x-flash firmware.bin    back up, update and verify a G32X\n"
          "  g32x-flash list\n"
          "  g32x-flash status [--service 0xID] [--report status.json]\n"
          "  g32x-flash plan   fw.bin [--from-dump dump.bin | --service 0xID] [--report plan.json]\n"
          "  g32x-flash flash  fw.bin [--backup backup.bin] [--chip-model PART] [--confirm-flash]\n"
          "  g32x-flash recover [--service 0xID]\n"
          "\n"
          "Options:\n"
          "  --status-report file.json cross-check an offline dump against a saved status\n"
          "  --chip-model PART         fallback for a chip with an independently known marking\n"
          "                            MX25L1605, MX25L1605D, MX25L1606E, MX25V16066, MX25V1606F,\n"
          "                            W25Q16DV, W25Q16JV-IQ, GD25Q16C\n"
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
    bool offline_plan = is_plan && from_dump_path != nil;
    NSString *report_path = options[@"--report"];
    if (is_flash && !report_path) report_path = [backup_path stringByAppendingString:@".flash.json"];
    NSString *report_partial = [report_path stringByAppendingString:@".partial"];
    NSString *trace_path = options[@"--trace"];

    /* Ensure all output files are distinct (and never alias input image). */
    NSMutableSet<NSArray *> *used_paths = [NSMutableSet new];
    for (NSString *p in @[image_path ?: @"", from_dump_path ?: @"",
                          backup_path ?: @"", backup_partial ?: @"",
                          report_path ?: @"", report_partial ?: @"", trace_path ?: @"", options[@"--status-report"] ?: @""]) {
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
        preserves[preserve_count++] = (RtkFlashRange){G32X_SETTINGS_BANK_OFFSET, G32X_BANK_SIZE};
    }
    for (size_t i = 0; i < custom_range_count; ++i) preserves[preserve_count++] = custom_ranges[i];

    int report_fd = -1, backup_fd = -1, lock_fd = -1;
    IOPMAssertionID display_awake = kIOPMNullAssertionID;
    IOPMAssertionID system_awake = kIOPMNullAssertionID;
    FILE *trace = NULL;
    NSArray<NSString *> *guards = nil;
    NSMutableArray<NSString *> *owned_guards = [NSMutableArray new];
    install_signal_handlers();
    if (report_path && (report_fd = reserve_report(report_path, report_partial)) < 0) {
        print_cli_notice(STDERR_FILENO, [NSString stringWithFormat:@"Could not create report %@: %s\n",
                                         report_path, strerror(errno)]);
        return interrupted ? 130 : 6;
    }

    NSMutableDictionary *report = [@{@"tool_version": @"0.1", @"command": command,
                                    @"started_utc": utc_now(), @"i2c_address_7bit": @74,
                                    @"success": @NO} mutableCopy];
    Native native = {.registry_lock_fd = -1, .delay_us = delay};
    RtkFlashSession session;
    rtk_flash_init(&session, (RtkFlashIO){
        .context = &native, .read = native_read, .write = native_write,
        .write_bytes = native_write_bytes, .now_ms = milliseconds,
        .sleep_ms = sleep_ms, .cancelled = was_cancelled});

    int exit_code = 3;
    NSString *completion_message = nil;
    @try {
        check_interrupted();
        if (is_flash) print_cli_text(STDERR_FILENO, [NSString stringWithFormat:@"Backup: %@\nReport: %@\n", backup_path, report_path]);
        if (model) report[@"marked_chip_model"] = model;
        if (fw_image) {
            report[@"image_file"] = image_path;
            report[@"image_bytes"] = @(fw_image.length);
            report[@"image_sha256"] = sha_data(fw_image);
            uint32_t sum = sum32_data(fw_image);
            report[@"image_sum16"] = [NSString stringWithFormat:@"0x%04x", sum & 0xffffu];
            report[@"image_sum32"] = [NSString stringWithFormat:@"0x%08x", sum];
            report[@"rcdtool_big_bin_checksum"] = [NSString stringWithFormat:@"%04X %04X", sum >> 16, sum & 0xffffu];
        }
        check_interrupted();
        if (offline_plan) {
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
            check_interrupted();
            if (!cur || cur.length != fw_image.length) {
                exit_code = 6; @throw @"Offline dump file could not be read or size differs from image.";
            }
            NSMutableData *merged = [fw_image mutableCopy];
            if (rtk_flash_apply_preserves(merged.mutableBytes, cur.bytes, (uint32_t)cur.length,
                                          preserves, preserve_count)) {
                exit_code = 2; @throw @"Preserve range out of bounds for image size.";
            }
            NSString *current_hash = sha_data(cur);
            check_interrupted();
            exit_code = 2;
            uint32_t unit = offline_erase_unit(from_dump_path, options[@"--status-report"], current_hash,
                                               (uint32_t)cur.length, profile, report);
            check_interrupted();
            NSString *merged_hash = sha_data(merged);
            NSString *plan_summary;
            uint32_t changed = report_plan(report, cur, fw_image, merged, unit, &plan_summary);
            check_interrupted();
            report[@"current_sha256"] = current_hash;
            report[@"merged_sha256"] = merged_hash;
            report[@"flash_modified"] = @NO;
            NSString *summary = [NSString stringWithFormat:@"%@Offline plan: %u / %u sectors differ; merged SHA-256: %@\n",
                                 plan_summary, changed, (uint32_t)(cur.length / RTK_FLASH_SECTOR_SIZE), merged_hash];
            require_stdout(summary, @"Could not write the offline plan to stdout.", &exit_code);
            report[@"offline_plan"] = @YES;
            exit_code = 0;
        } else {
            if (!load_api()) @throw @"IOAVService API unavailable. This version requires Apple Silicon.";
            NSArray *inventory = displays();
            check_interrupted();
            if (!inventory) @throw @"Could not enumerate display services.";
            report[@"displays"] = inventory;
            if (is_list) {
                if (!print_display_list(inventory)) { exit_code = 6; @throw @"Could not write display list to stdout."; }
                check_interrupted();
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
                NSString *lock_key = target[@"registry_path"];
                if (!lock_key.length) @throw @"A stable connector path is required to reconnect after a reset.";
                NSString *lock_hash = sha_data([lock_key dataUsingEncoding:NSUTF8StringEncoding]);
                lock_fd = acquire_display_lock([lock_hash substringToIndex:16]);
                if (lock_fd < 0) @throw @"Another instance is using this display or the lock is unavailable.";
                guards = pending_paths(target, lock_hash);
                if (display_has_pending_image(guards))
                    @throw @"An unfinished update requires verified service recovery. See its backup and report.";
                if (is_flash && !confirm_flash) {
                    check_interrupted();
                    NSString *prompt = [NSString stringWithFormat:@"Back up and update %@ (%@) from %@? [y/N] ",
                                        target[@"name"], target[@"service_id"], image_path];
                    if (!print_cli_text(STDERR_FILENO, prompt)) {
                        check_interrupted();
                        exit_code = 6; @throw @"Could not display the update confirmation.";
                    }
                    if (!read_confirmation()) {
                        exit_code = 130; @throw @"Update cancelled before ISP entry.";
                    }
                }
                check_interrupted();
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
                if (interrupted) { exit_code = 130; @throw @"Interrupted before ISP entry."; }
                if (is_recover) {
                    if (rtk_flash_recover(&session)) {
                        if (session.reset_attempted) exit_code = 7;
                        @throw [NSString stringWithUTF8String:session.error];
                    }
                    completion_message = @"Controller restarted; ISP bit cleared.\n";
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
                        NSMutableString *out = [NSMutableString stringWithFormat:
                            @"JEDEC: %02X %02X %02X (%s, %u bytes), REMS=%02X %02X, RES=%02X, SR1=%02X",
                            chip.jedec[0], chip.jedec[1], chip.jedec[2], chip.family, chip.capacity,
                            probe.rems[0], probe.rems[1], probe.res, st.sr1];
                        if (st.has_sr2) [out appendFormat:@", SR2=%02X", st.sr2];
                        if (st.has_sr3) [out appendFormat:@", SR3=%02X", st.sr3];
                        if (probe.has_scur) [out appendFormat:@", SCUR=%02X", probe.scur];
                        if (probe.sfdp.supported) {
                            [out appendFormat:@", SFDP=%u.%u (density=%u, 4KiB_0x20=%s, tables=%zu)\n",
                                probe.sfdp.major_rev, probe.sfdp.minor_rev,
                                probe.sfdp.density_bytes,
                                probe.sfdp.erase_4k_20_confirmed ? "yes" : "no",
                                probe.sfdp.table_count];
                            for (size_t i = 1; i < probe.sfdp.table_count; ++i) {
                                const RtkSfdpTable *t = &probe.sfdp.tables[i];
                                [out appendFormat:@"SFDP table[%zu]: id=0x%02X rev=%u.%u offset=0x%06X dwords=%u data=%@\n",
                                    i, t->id_lsb, t->major_rev, t->minor_rev, t->offset, t->dwords,
                                    hex_data(t->raw_data, t->raw_data_len)];
                            }
                        } else {
                            [out appendString:@", SFDP=none\n"];
                        }
                        require_stdout(out, @"Could not write status output to stdout.", &exit_code);
                        exit_code = 0;
                    } else {
                        if (fw_image.length != chip.capacity)
                            @throw @"Firmware image size does not match physical flash chip capacity.";
                        exit_code = 5;

                        /* Sanity-check single-byte vs block read before reading full flash. */
                        uint8_t s1[256], s2[256];
                        MemSink ms1 = {s1, 256, 0}, ms2 = {s2, 256, 0};
                        if (rtk_flash_read_region(&session, 0, 256, 1, mem_sink, &ms1) ||
                            rtk_flash_read_region(&session, 0, 256, MAX(read_chunk, 2u), mem_sink, &ms2))
                            @throw [NSString stringWithUTF8String:session.error];
                        if (ms1.done != 256 || ms2.done != 256 || memcmp(s1, s2, 256) != 0)
                            @throw @"Byte and block reads differ on first 256 bytes; aborting.";

                        if (!varied_sample(s1, sizeof(s1)))
                            @throw @"Uniform flash sample. Cannot verify the backup read path.";
                        /* Read full current flash (and verify with second pass before flashing). */
                        if (is_flash)
                            print_cli_text(STDERR_FILENO, [NSString stringWithFormat:
                                @"Reading the full %u-byte backup in block and bytewise passes.\n", chip.capacity]);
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
                            size_t reference_chunk = backup_reference_chunk(read_chunk);
                            report[@"backup_read_chunks"] = @[@(read_chunk), @(reference_chunk)];
                            report[@"backup_verification_method"] = @"bytewise_and_block";
                            if (rtk_flash_read_region(&session, 0, RTK_REFERENCE_PREFIX, reference_chunk, mem_sink, &ver_sink) ||
                                rtk_flash_read_region(&session, RTK_REFERENCE_PREFIX, chip.capacity - RTK_REFERENCE_PREFIX,
                                                      reference_chunk, mem_sink, &ver_sink))
                                @throw [NSString stringWithUTF8String:session.error];
                            if (cur_sink.done != chip.capacity || ver_sink.done != chip.capacity ||
                                memcmp(current.bytes, verify_cur.bytes, chip.capacity) != 0)
                                @throw @"Two pre-flash reads of current flash differ; aborting before any write.";
                            if (write_all(backup_fd, current.bytes, current.length) || fsync(backup_fd) ||
                                publish_file(backup_partial, backup_path, report)) {
                                exit_code = 6; @throw @"Could not save verified pre-flash backup; aborting before any write.";
                            }
                            NSData *on_disk = [NSData dataWithContentsOfFile:backup_path];
                            if (![current isEqualToData:on_disk]) {
                                exit_code = 6; @throw @"Published backup differs from the verified flash reads.";
                            }
                            report[@"backup_verified"] = @YES;
                            report[@"backup_sha256"] = cur_sha;
                            require_stdout([NSString stringWithFormat:@"Verified backup saved: %@\n", backup_path],
                                           @"Could not print the backup path.", &exit_code);
                        }

                        NSMutableData *merged = [fw_image mutableCopy];
                        if (rtk_flash_apply_preserves(merged.mutableBytes, current.bytes, chip.capacity,
                                                      preserves, preserve_count)) {
                            exit_code = 2; @throw @"Preserve range out of bounds for flash capacity.";
                        }
                        NSString *merged_sha = sha_data(merged);
                        NSString *plan_summary;
                        uint32_t changed = report_plan(report, current, fw_image, merged, unit, &plan_summary);
                        report[@"merged_sha256"] = merged_sha;
                        if (is_plan) report[@"flash_modified"] = @NO;
                        require_stdout(plan_summary, @"Could not write the plan to stdout.", &exit_code);

                        if (is_plan) {
                            NSString *result = [NSString stringWithFormat:@"Live plan: %u / %u sectors differ; merged SHA-256: %@\n",
                                                changed, chip.capacity / RTK_FLASH_SECTOR_SIZE, merged_sha];
                            require_stdout(result, @"Could not write the plan to stdout.", &exit_code);
                            exit_code = 0;
                        } else if (changed == 0) {
                            report[@"flash_modified"] = @NO;
                            report[@"final_verify_matched"] = @YES;
                            completion_message = @"Flash already matches target image; 0 sectors modified.\n";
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
                                    if (session.rollback_mismatched_units) {
                                        report[@"rollback_mismatched_units"] = @(session.rollback_mismatched_units);
                                        report[@"rollback_first_mismatch_unit"] = @(session.rollback_first_mismatch_unit);
                                    }
                                    if (rc) report[@"rollback_error"] = [NSString stringWithUTF8String:session.error];
                                }
                                @throw cause;
                            }
                            /* write_diff compared every byte of the full readback to merged. */
                            report[@"final_readback_sha256"] = merged_sha;
                            report[@"final_verify_matched"] = @YES;

                            if (rtk_flash_protect(&session))
                                @throw [NSString stringWithUTF8String:session.error];
                            completion_message = [NSString stringWithFormat:
                                @"Flash complete and verified (%u sectors updated).\nSHA-256: %@\n",
                                stats.sectors_verified, merged_sha];
                            exit_code = 0;
                        }
                    }
                }
            }
        }
    } @catch (id reason) {
        NSString *text = [reason isKindOfClass:[NSString class]] ? reason : [reason description];
        if ((is_list || offline_plan) && interrupted) text = @"Interrupted.";
        report[@"error"] = text;
    } @finally {
        bool interrupted_before_cleanup = (interrupted != 0);
        if (interrupted_before_cleanup && (is_list || offline_plan) && !exit_code) {
            exit_code = 130;
            report[@"error"] = @"Interrupted.";
        }
        if (session.entry_attempted && (!session.reset_confirmed || session.protection_pending) && rtk_flash_finish(&session)) {
            report[@"cleanup_error"] = [NSString stringWithUTF8String:session.cleanup_error];
            exit_code = 7;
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
        close_partial_file(backup_fd, backup_partial);
        if (trace) fclose(trace);
        if (native.service) CFRelease(native.service);
        if (native.identity) CFRelease(native.identity);
        release_service_lock(&native);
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
        if (report_fd >= 0 && !finish_report(report_fd, report_partial, report_path, report)) {
            print_cli_notice(STDERR_FILENO, @"Could not finalize JSON report.\n");
            if (!exit_code) exit_code = 6;
        }
    }
    print_session_diagnostics(report);
    if (completion_message) print_cli_notice(STDOUT_FILENO, completion_message);
    return exit_code;
}}

#ifndef G32X_TESTING
int main(int argc, const char *argv[]) { return g32x_flash_main(argc, argv); }
#endif
