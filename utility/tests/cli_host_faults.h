/* Host failures for subprocess tests. Both entry points use the model transport. */
static NSArray<NSDictionary *> *failed_enumeration(void) { return nil; }

static void interrupt_after_reservation(void) { raise(SIGINT); }

static NSArray<NSDictionary *> *inventory_at_interrupt;
static NSArray<NSDictionary *> *interrupt_during_discovery(void) {
    raise(SIGINT);
    return inventory_at_interrupt;
}

static int report_sync_failure(int fd) { (void)fd; errno = EIO; return -1; }

static int fail_second_report_sync(int fd) {
    static unsigned calls;
    return ++calls == 2 ? report_sync_failure(fd) : fsync(fd);
}

static int report_publish_conflict(const char *src, const char *dst, unsigned flags) {
    (void)src; (void)dst; (void)flags;
    errno = EEXIST;
    return -1;
}

static NSArray<NSDictionary *> *kill_during_enumeration(void) {
    raise(SIGKILL);
    return nil;
}

static int kill_before_report_publish(int fd) {
    (void)fd;
    raise(SIGKILL);
    return -1;
}

/* Synchronize at the first write to the selected stream. A gated test can
 * arrange a competing writer before releasing the actual syscall. */
static int watched_stream, console_sync_fd;
static bool gate_console_write;
static void synchronize_console_write(int fd) {
    if (fd != watched_stream) return;
    test_before_console_write_fn = NULL;
    if (gate_console_write) {
        char reply;
        if (write(console_sync_fd, "R", 1) != 1) return;
        ssize_t n;
        do { n = read(console_sync_fd, &reply, 1); } while (n < 0 && errno == EINTR);
        if (n != 1 || reply != 'G') return;
    }
    (void)write(console_sync_fd, "W", 1);
}

static NSArray *configure_cli_host(NSArray *inventory) {
    const char *sync_fd = getenv("G32X_TEST_CONSOLE_SYNC_FD");
    if (sync_fd) {
        console_sync_fd = atoi(sync_fd);
        watched_stream = getenv("G32X_TEST_WATCH_STDERR") ? STDERR_FILENO : STDOUT_FILENO;
        gate_console_write = getenv("G32X_TEST_GATE_WRITE") != NULL;
        test_before_console_write_fn = synchronize_console_write;
    }
    NSString *fault = NSProcessInfo.processInfo.environment[@"G32X_TEST_FAULT"];
    if ([fault isEqual:@"interrupt_after_reservation"]) test_report_reserved_fn = interrupt_after_reservation;
    if ([fault isEqual:@"interrupt_during_discovery"]) {
        inventory_at_interrupt = inventory;
        test_displays_fn = interrupt_during_discovery;
    }
    if ([fault isEqual:@"enumeration"] || [fault isEqual:@"enumeration_and_publish"])
        test_displays_fn = failed_enumeration;
    if ([fault isEqual:@"report_publish"] || [fault isEqual:@"enumeration_and_publish"])
        test_renamex_np_fn = report_publish_conflict;
    if ([fault isEqual:@"empty_inventory"]) return @[];
    if ([fault isEqual:@"report_fsync"]) test_report_fsync_fn = report_sync_failure;
    if ([fault isEqual:@"final_fsync"]) test_report_fsync_fn = fail_second_report_sync;
    if ([fault isEqual:@"report_kill"]) test_report_fsync_fn = kill_before_report_publish;
    if ([fault isEqual:@"early_kill"]) test_displays_fn = kill_during_enumeration;
    if ([fault isEqual:@"missing_connector"]) {
        NSMutableDictionary *d = [inventory.firstObject mutableCopy];
        [d removeObjectForKey:@"registry_path"];
        return @[d];
    }
    return inventory;
}
