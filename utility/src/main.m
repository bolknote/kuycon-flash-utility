#include "rtk_read.h"
#include "ioav_host.h"

#define publish_dump publish_file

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
    uint8_t disk_block[4096];
    uint32_t disk_start, disk_end;
    bool file_error;
    char error[256];
} DumpSink;

static int dump_sink(void *context, uint32_t offset, const uint8_t *data, size_t length) {
    DumpSink *s = context;
    if (offset != s->done || length > RTK_MAX_CHUNK || length > s->capacity - s->done) {
        snprintf(s->error, sizeof(s->error), "Unexpected dump offset."); return -1;
    }
    if (s->pass == 1) {
        if (write_all(s->fd, data, length)) {
            s->file_error = true;
            snprintf(s->error, sizeof(s->error), "File write: %s", strerror(errno)); return -1;
        }
        memcpy(s->image + offset, data, length);
    } else {
        if (offset == 0 || offset < s->disk_start || offset + length > s->disk_end) {
            size_t size = MIN(sizeof(s->disk_block), s->capacity - offset);
            s->disk_start = s->disk_end = offset;
            size_t got = 0;
            while (got < size) {
                ssize_t n = pread(s->fd, s->disk_block + got, size - got, (off_t)(offset + got));
                if (n < 0 && errno == EINTR) continue;
                if (n <= 0) {
                    s->file_error = true;
                    snprintf(s->error, sizeof(s->error), "Reading first-pass dump failed."); return -1;
                }
                got += (size_t)n;
            }
            s->disk_end = offset + (uint32_t)size;
        }
        const uint8_t *previous = s->disk_block + (offset - s->disk_start);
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
        print_cli_text(STDERR_FILENO, [NSString stringWithFormat:@"Reading pass %u/2: %u / %u bytes (%.1f%%)\n",
                                      s->pass, s->done, s->capacity, 100.0 * s->done / s->capacity]);
        s->last_progress = now;
    }
    return 0;
}

static void usage(FILE *out) {
    fputs("g32x-dump 0.1 — Kuycon G32X flash reader (macOS 13+, Intel and Apple Silicon)\n"
          "\n"
          "  g32x-dump                 back up the display to a new file\n"
          "  g32x-dump list\n"
          "  g32x-dump probe [--service 0xID] [--report probe.json]\n"
          "  g32x-dump id    [--service 0xID] [--report id.json]\n"
          "  g32x-dump dump  [--service 0xID] [--output G32X-backup.bin] [--fast]\n"
          "  g32x-dump recover [--service 0xID]\n"
          "\n"
          "Common options: --delay-us 200; --trace trace.jsonl\n"
          "Dump options: --chunk 128 (1..256); --report file.json\n"
          "  --fast  compare two block sizes for a quicker diagnostic capture\n"
          "Without --service, exactly one G32X with valid EDID must be present.\n"
          "probe reads the ISP register. id and dump enter ISP and restart the\n"
          "monitor on exit. The picture may temporarily disappear.\n"
          "dump reads the detected capacity twice and never overwrites files.\n"
          "recover explicitly restarts a monitor already in ISP mode.\n"
          "Flash programming, erase and unprotect commands are unavailable.\n", out);
}

static int g32x_main(int argc, const char *argv[]) { @autoreleasepool {
    if (argc > 1 && (!strcmp(argv[1], "--help") || !strcmp(argv[1], "help"))) { usage(stdout); return 0; }
    if (argc > 1 && !strcmp(argv[1], "--version")) { puts("g32x-dump 0.1"); return 0; }
    bool implicit_dump = argc <= 1 || argv[1][0] == '-';
    NSString *command = implicit_dump ? @"dump" : [NSString stringWithUTF8String:argv[1]];
    if (!command || ![@[@"list", @"probe", @"id", @"dump", @"recover"] containsObject:command]) {
        usage(stderr); return 2;
    }
    NSMutableDictionary<NSString *, NSString *> *options = [NSMutableDictionary new];
    bool fast = false;
    for (int i = implicit_dump ? 1 : 2; i < argc; ++i) {
        NSString *key = [NSString stringWithUTF8String:argv[i]];
        if ([key isEqual:@"--fast"] && [command isEqual:@"dump"] && !fast) {
            fast = true;
            continue;
        }
        if (!key || ![@[@"--service", @"--output", @"--report", @"--chunk", @"--delay-us", @"--trace"] containsObject:key] || i+1 >= argc || options[key]) {
            fprintf(stderr, "Invalid or duplicate option: %s\n", argv[i]); return 2;
        }
        NSString *val = [NSString stringWithUTF8String:argv[++i]];
        if (!val || val.length == 0) {
            fprintf(stderr, "Invalid value for %s\n", key.UTF8String); return 2;
        }
        options[key] = val;
    }
    bool is_list = [command isEqualToString:@"list"];
    bool is_dump = [command isEqualToString:@"dump"];
    if ((!is_dump && (options[@"--output"] || options[@"--chunk"])) ||
        (is_list && (options[@"--service"] || options[@"--delay-us"] || options[@"--trace"]))) {
        usage(stderr); return 2;
    }
    size_t chunk = 128;
    useconds_t delay = 200;
    uint64_t service_filter = 0;
    for (NSString *key in @[@"--chunk", @"--delay-us", @"--service"]) {
        if (!options[key]) continue;
        bool is_service = [key isEqualToString:@"--service"];
        unsigned long long n = 0;
        if (!parse_u64(options[key].UTF8String, is_service, &n) ||
            ([key isEqualToString:@"--chunk"] && (n < 1 || n > RTK_MAX_CHUNK)) ||
            ([key isEqualToString:@"--delay-us"] && n > 100000) ||
            (is_service && n == 0)) {
            fprintf(stderr, "Invalid value for %s\n", key.UTF8String); return 2;
        }
        if ([key isEqualToString:@"--chunk"]) chunk = (size_t)n;
        if ([key isEqualToString:@"--delay-us"]) delay = (useconds_t)n;
        if (is_service) service_filter = (uint64_t)n;
    }
    for (NSString *key in @[@"--output", @"--report", @"--trace"]) {
        if (options[key] && !valid_file_arg(options[key])) {
            fprintf(stderr, "Invalid file path for %s\n", key.UTF8String); return 2;
        }
    }
    NSString *output = options[@"--output"] ?: (is_dump ? default_backup_path() : nil);
    NSString *partial = output ? [output stringByAppendingString:@".partial"] : nil;
    NSString *report_path = options[@"--report"];
    if (is_dump && !report_path) report_path = [output stringByAppendingString:@".json"];
    NSString *report_partial = [report_path stringByAppendingString:@".partial"];
    NSString *trace_path = options[@"--trace"];
    NSMutableSet<NSArray *> *used_paths = [NSMutableSet new];
    for (NSString *p in @[output ?: @"", partial ?: @"", report_path ?: @"", report_partial ?: @"", trace_path ?: @""]) {
        if (p.length == 0) continue;
        NSArray *key = output_path_key(p);
        if (!key) {
            fprintf(stderr, "Could not inspect the directory for %s: %s\n", p.fileSystemRepresentation, strerror(errno));
            return 6;
        }
        if ([used_paths containsObject:key]) {
            fprintf(stderr, "Output file paths must be distinct: %s\n", p.fileSystemRepresentation); return 2;
        }
        [used_paths addObject:key];
    }
    int report_fd = -1, dump_fd = -1, lock_fd = -1;
    IOPMAssertionID display_awake = kIOPMNullAssertionID;
    IOPMAssertionID system_awake = kIOPMNullAssertionID;
    FILE *trace = NULL;
    install_signal_handlers();
    if (report_path && (report_fd = reserve_report(report_path, report_partial)) < 0) {
        print_cli_notice(STDERR_FILENO, [NSString stringWithFormat:@"Could not create report %@: %s\n",
                                         report_path, strerror(errno)]);
        return interrupted ? 130 : 6;
    }
    NSMutableDictionary *report = [@{@"tool_version": @"0.1", @"command": command, @"started_utc": utc_now(),
                                    @"i2c_address_7bit": @74, @"flash_mutation_commands_available": @NO,
                                    @"success": @NO} mutableCopy];
    Native native = {.registry_lock_fd = -1, .delay_us = delay};
    RtkSession session;
    rtk_init(&session, (RtkIO){.context = &native, .read = native_read, .write = native_write,
                    .now_ms = milliseconds, .sleep_ms = sleep_ms, .cancelled = was_cancelled});
    int exit_code = 3;
    NSString *completion_message = nil;
    @try {
        check_interrupted();
        if (is_dump) print_cli_text(STDERR_FILENO, [NSString stringWithFormat:@"Backup: %@\nReport: %@\n", output, report_path]);
        check_interrupted();
        if (!load_api()) @throw @"IOAVService API unavailable. This version requires Apple Silicon.";
        NSArray *inventory = displays();
        check_interrupted();
        if (!inventory) @throw @"Could not enumerate display services.";
        report[@"displays"] = inventory;
        if (is_list) {
            if (!print_display_list(inventory)) { exit_code = 6; @throw @"Could not write display list to stdout."; }
            if (!inventory.count) print_cli_text(STDERR_FILENO, @"No external IOAV displays found.\n");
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
            if (matches.count != 1) @throw @"Could not select a unique Kuycon G32X. Run list and specify --service if multiple units are connected. Use Terminal outside the sandbox.";
            NSDictionary *target = matches[0];
            report[@"display"] = target;
            if (![command isEqualToString:@"probe"] && ![target[@"registry_path"] length])
                @throw @"A stable connector path is required to reconnect after a reset.";
            print_cli_text(STDERR_FILENO, [NSString stringWithFormat:@"Display: %@, service %@\n",
                                           target[@"name"], target[@"service_id"]]);
            NSString *lock_key = [target[@"registry_path"] length] ? target[@"registry_path"] : target[@"edid_sha256"];
            NSString *lock_hash = sha_data([lock_key dataUsingEncoding:NSUTF8StringEncoding]);
            lock_fd = acquire_display_lock([lock_hash substringToIndex:16]);
            if (lock_fd < 0) @throw @"Another instance is using this display or the lock is unavailable.";
            if (![command isEqualToString:@"probe"] && display_has_pending_image(pending_paths(target, lock_hash)))
                @throw @"An unfinished flash update blocks automatic restart. See its backup and report.";
            if (!open_locked_display(&native, target))
                @throw @"Could not lock the display service or verify its EDID.";
            native.identity = (CFDictionaryRef)CFRetain((__bridge CFDictionaryRef)target);
            if (trace_path) {
                int fd = reserve_file(trace_path);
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
            if (pm_create_assertion(kIOPMAssertionTypePreventUserIdleDisplaySleep,
                        kIOPMAssertionLevelOn, CFSTR("G32X ISP diagnostic read"), &display_awake) ||
                pm_create_assertion(kIOPMAssertionTypePreventUserIdleSystemSleep,
                        kIOPMAssertionLevelOn, CFSTR("G32X ISP diagnostic read"), &system_awake))
                @throw @"Could not prevent automatic sleep of the Mac and display. ISP was not entered.";
            report[@"idle_sleep_prevented_during_session"] = @YES;
            if (interrupted) { exit_code = 130; @throw @"Interrupted before ISP entry."; }
            if ([command isEqualToString:@"probe"]) {
                uint8_t mode;
                if (rtk_probe(&session, &mode)) @throw [NSString stringWithUTF8String:session.error];
                report[@"mode_register"] = @(mode);
                report[@"isp_already_active"] = ((mode & 0x80) != 0 ? @YES : @NO);
                report[@"isp_entry_tested"] = @NO;
                require_stdout([NSString stringWithFormat:@"Address 0x4A responds; register 6F = %02X. ISP was not entered.\n", mode],
                               @"Could not write the probe result to stdout.", &exit_code);
                exit_code = 0;
            } else if ([command isEqualToString:@"recover"]) {
                if (rtk_recover(&session)) {
                    if (session.reset_attempted) exit_code = 7;
                    @throw [NSString stringWithUTF8String:session.error];
                }
                completion_message = @"Controller restarted; ISP bit cleared.\n";
                exit_code = 0;
            } else {
                exit_code = 4;
                print_cli_text(STDERR_FILENO, @"Entering ISP for reading. The monitor will restart on completion.\n");
                if (rtk_enter(&session)) @throw [NSString stringWithUTF8String:session.error];
                RtkFlash flash;
                if (rtk_identify(&session, &flash)) @throw [NSString stringWithUTF8String:session.error];
                report[@"jedec_id"] = hex_data(flash.jedec, 3);
                report[@"capacity_bytes"] = @(flash.capacity);
                report[@"capacity_known"] = (flash.capacity != 0 ? @YES : @NO);
                if (flash.family) report[@"flash_family"] = [NSString stringWithUTF8String:flash.family];
                NSString *id_line = flash.capacity
                    ? [NSString stringWithFormat:@"JEDEC ID: %02X %02X %02X; capacity: %u bytes\n", flash.jedec[0], flash.jedec[1], flash.jedec[2], flash.capacity]
                    : [NSString stringWithFormat:@"JEDEC ID: %02X %02X %02X; capacity unknown\n", flash.jedec[0], flash.jedec[1], flash.jedec[2]];
                if (!is_dump) {
                    require_stdout(id_line, @"Could not write the flash ID to stdout.", &exit_code);
                    exit_code = 0;
                } else {
                    print_cli_text(STDOUT_FILENO, id_line);
                    if (!flash.capacity || flash.capacity < 0x200000)
                        @throw @"Capacity not verified for this G32X flash ID. ID recorded; skipping the assumed 2 MiB read.";
                    RtkSfdpInfo sf = {0};
                    int sf_rc = rtk_read_sfdp(&session, &sf);
                    if (sf_rc) {
                        report[@"sfdp_read_error"] = session.error[0] ?
                            [NSString stringWithUTF8String:session.error] : @"Unreadable SFDP table";
                        if (interrupted) @throw @"Interrupted while reading SFDP.";
                    }
                    if (!sf_rc || (sf.supported && sf.raw_bfpt_len > 0)) {
                        report_sfdp(report, &sf);
                        if (sf_rc) [report removeObjectForKey:@"sfdp_tables"]; /* Partial vendor capture. */
                        const char *error = rtk_sfdp_capacity_error(&sf, flash.capacity);
                        if (error) @throw [NSString stringWithUTF8String:error];
                    } else if (sf.supported) @throw report[@"sfdp_read_error"];
                    exit_code = 5;
                    /* Compare single-byte and chosen-size reads before a full
                     * dump. This catches API framing/offset quirks that could
                     * otherwise repeat deterministically in both full passes. */
                    ReadSample single = {0}, block = {0};
                    if (rtk_read_region(&session, 0, 256, 1, sample_sink, &single) ||
                        rtk_read_region(&session, 0, 256, MAX(chunk, 2u), sample_sink, &block))
                        @throw [NSString stringWithUTF8String:session.error];
                    if (single.used != 256 || block.used != 256 || memcmp(single.bytes, block.bytes, 256))
                        @throw @"Byte and block reads differ for the first 256 bytes. Full dump did not start.";
                    if (!varied_sample(single.bytes, 256)) @throw @"The first 256 bytes are uniform. Could not validate the read; full dump did not start.";
                    report[@"single_byte_vs_block_read_verified"] = @YES;
                    report[@"first_256_sha256"] = sha_data([NSData dataWithBytes:single.bytes length:256]);
                    NSMutableData *image = [NSMutableData dataWithLength:flash.capacity];
                    if (!image) { exit_code = 6; @throw @"Out of memory allocating dump buffer."; }
                    DumpSink sink = {.fd = dump_fd, .capacity = flash.capacity, .image = image.mutableBytes};
                    NSString *first_hash = nil;
                    size_t reference_chunk = fast ? fast_dump_reference_chunk(chunk) : backup_reference_chunk(chunk);
                    bool bytewise = chunk == 1 || reference_chunk == 1;
                    report[@"backup_read_chunks"] = @[@(chunk), @(reference_chunk)];
                    report[@"backup_verification_method"] = bytewise ? @"bytewise_and_block" : @"two_block_sizes";
                    if (!bytewise) print_cli_text(STDERR_FILENO, @"Fast capture uses two block sizes. Both reads can share a FIFO error.\n");
                    for (unsigned pass = 1; pass <= 2; ++pass) {
                        sink.pass = pass; sink.done = 0; sink.file_error = false; sink.error[0] = 0; sink.last_progress = milliseconds(NULL);
                        CC_SHA256_Init(&sink.hash);
                        int r;
                        if (pass == 1) {
                            r = rtk_read_region(&session, 0, flash.capacity, chunk, dump_sink, &sink);
                        } else {
                            /* Shift the FIFO restart addresses as well as the transfer length. */
                            r = rtk_read_region(&session, 0, RTK_REFERENCE_PREFIX, reference_chunk, dump_sink, &sink) ||
                                rtk_read_region(&session, RTK_REFERENCE_PREFIX, flash.capacity - RTK_REFERENCE_PREFIX,
                                                reference_chunk, dump_sink, &sink);
                        }
                        report[[NSString stringWithFormat:@"pass%u_bytes", pass]] = @(sink.done);
                        unsigned char digest[CC_SHA256_DIGEST_LENGTH];
                        CC_SHA256_Final(digest, &sink.hash);
                        NSString *hash = hex_data(digest, sizeof(digest));
                        if (r) {
                            if (sink.file_error) exit_code = 6;
                            @throw (sink.error[0] ? [NSString stringWithUTF8String:sink.error] : [NSString stringWithUTF8String:session.error]);
                        }
                        if (sink.done != flash.capacity) @throw @"Incomplete full-flash read.";
                        if (pass == 1) {
                            first_hash = hash; report[@"sha256"] = hash;
                            if (fsync(dump_fd)) { exit_code = 6; @throw @"Could not synchronize the dump to disk."; }
                        } else {
                            report[@"verification_sha256"] = hash;
                            if (![first_hash isEqualToString:hash]) @throw @"SHA-256 digests of the two reads differ.";
                        }
                    }
                    report[@"two_full_reads_identical"] = @YES;
                    bool plausible = g32x_markers(image);
                    report[@"g32x_firmware_markers_found"] = @(plausible);
                    if (!plausible) @throw @"Reads agree but the G32X/RTD2738 markers are missing. Data retained in .partial for analysis.";
                    if (fsync(dump_fd)) { exit_code = 6; @throw @"Could not synchronize the dump to disk."; }
                    if (interrupted) @throw @"Interrupted before publication. The .partial file was retained.";
                    if (publish_dump(partial, output, report)) {
                        exit_code = 6; @throw @"Could not publish the dump without overwriting an existing file. The .partial file was retained.";
                    }
                    report[@"dump_file"] = output;
                    report[@"dump_verified"] = @(bytewise);
                    completion_message = [NSString stringWithFormat:@"%s saved: %@\nSHA-256: %@\n",
                                          bytewise ? "Verified backup" : "Fast capture", output, first_hash];
                    exit_code = 0;
                }
            }
        }
    } @catch (id reason) {
        NSString *text = [reason isKindOfClass:[NSString class]] ? reason : [reason description];
        if (is_list && interrupted) text = @"Interrupted.";
        report[@"error"] = text;
    } @finally {
        const bool interrupted_before_cleanup = interrupted != 0;
        if (interrupted_before_cleanup && is_list && !exit_code) {
            exit_code = 130;
            report[@"error"] = @"Interrupted.";
        }
        if (session.entry_attempted && !session.reset_confirmed && rtk_finish(&session)) {
            report[@"cleanup_error"] = [NSString stringWithUTF8String:session.cleanup_error];
            exit_code = 7;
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
        close_partial_file(dump_fd, partial);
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
            print_cli_notice(STDERR_FILENO, @"Could not finalize the JSON report.\n");
            if (!exit_code) exit_code = 6;
        }
    }
    print_session_diagnostics(report);
    if (completion_message) print_cli_notice(STDOUT_FILENO, completion_message);
    return exit_code;
}}

#ifndef G32X_TESTING
int main(int argc, const char *argv[]) { return g32x_main(argc, argv); }
#endif
