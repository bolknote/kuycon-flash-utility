/* Host failures for subprocess tests. Both entry points use the model transport. */
static NSArray<NSDictionary *> *failed_enumeration(void) { return nil; }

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

static NSArray *configure_cli_host(NSArray *inventory) {
    NSString *fault = NSProcessInfo.processInfo.environment[@"G32X_TEST_FAULT"];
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
