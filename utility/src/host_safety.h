#ifndef G32X_HOST_SAFETY_H
#define G32X_HOST_SAFETY_H

#import <Foundation/Foundation.h>
#include <errno.h>
#include <fcntl.h>
#include <sys/file.h>
#include <sys/stat.h>
#include <unistd.h>

#ifdef G32X_TESTING
static NSString *test_lock_directory;
static long (*test_case_sensitivity)(const char *, int);
#endif

static NSString *shared_lock_directory(void) {
#ifdef G32X_TESTING
    if (test_lock_directory) return test_lock_directory;
#endif
    return @"/private/tmp";
}

static int acquire_file_lock(NSString *path, int flags, mode_t mode) {
    int fd = open(path.fileSystemRepresentation,
                  flags | O_CREAT | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK, mode);
    if (fd < 0) return -1;
    struct stat st;
    if (fstat(fd, &st) || !S_ISREG(st.st_mode) || st.st_nlink != 1 || flock(fd, LOCK_EX | LOCK_NB)) {
        close(fd);
        return -1;
    }
    return fd;
}

static int acquire_display_lock(NSString *key) {
    NSString *name = [NSString stringWithFormat:@"g32x-device-%@.lock", key];
    return acquire_file_lock([shared_lock_directory() stringByAppendingPathComponent:name], O_RDONLY, 0644);
}

/* Coordinate with released readers that lock the current user's decimal IORegistry ID. */
static int acquire_legacy_lock(NSString *key) {
#ifdef G32X_TESTING
    NSString *directory = test_lock_directory;
#else
    NSString *directory = NSTemporaryDirectory();
#endif
    NSString *name = [NSString stringWithFormat:@"g32x-isp-%@.lock", key];
    return acquire_file_lock([directory stringByAppendingPathComponent:name], O_RDWR, 0600);
}

/* Both tools consult the same guard after the exclusive display lock is held.
 * EDID survives service renumbering and prevents a reset from another connector. */
static NSString *pending_image_path(NSString *edid_hash) {
    NSString *name = [NSString stringWithFormat:@"g32x-device-%@.pending", edid_hash];
    return [shared_lock_directory() stringByAppendingPathComponent:name];
}

static NSArray<NSString *> *pending_paths(NSDictionary *display, NSString *connector_hash) {
    NSString *edid = pending_image_path(display[@"edid_sha256"]);
    if (!display[@"registry_path"]) return @[edid];
    NSString *port = [@"port-" stringByAppendingString:connector_hash];
    return @[edid, pending_image_path(port)];
}

static bool has_pending_image(NSString *path) {
    struct stat st;
    return lstat(path.fileSystemRepresentation, &st) == 0 || errno != ENOENT;
}

static bool display_has_pending_image(NSArray<NSString *> *paths) {
    for (NSString *path in paths) if (has_pending_image(path)) return true;
    return false;
}

/* Include a nonce so independent or simultaneous runs always use fresh names.
 * Exclusive file creation and publication still protect explicit and default paths. */
static NSString *default_backup_path(void) {
    NSISO8601DateFormatter *formatter = [NSISO8601DateFormatter new];
    NSString *stamp = [[formatter stringFromDate:[NSDate date]] stringByReplacingOccurrencesOfString:@":" withString:@""];
    return [NSString stringWithFormat:@"G32X-backup-%@-%@.bin", stamp, NSUUID.UUID.UUIDString];
}

static NSArray *output_path_key(NSString *path) {
    NSURL *url = [NSURL fileURLWithPath:path];
    NSURL *parent = url.URLByDeletingLastPathComponent;
    struct stat directory;
    if (stat(parent.fileSystemRepresentation, &directory)) return nil;
    if (!S_ISDIR(directory.st_mode)) { errno = ENOTDIR; return nil; }
    long cs;
#ifdef G32X_TESTING
    if (test_case_sensitivity) cs = test_case_sensitivity(parent.fileSystemRepresentation, _PC_CASE_SENSITIVE);
    else
#endif
        cs = pathconf(parent.fileSystemRepresentation, _PC_CASE_SENSITIVE);
    NSString *name = url.lastPathComponent.decomposedStringWithCanonicalMapping;
    if (cs <= 0)
        name = [name stringByFoldingWithOptions:NSCaseInsensitiveSearch
                                         locale:[NSLocale localeWithLocaleIdentifier:@"en_US_POSIX"]];
    return @[@(directory.st_dev), @(directory.st_ino), name];
}

static bool has_marker(NSData *data, const char *marker) {
    NSData *m = [NSData dataWithBytes:marker length:strlen(marker)];
    return [data rangeOfData:m options:0 range:NSMakeRange(0, data.length)].location != NSNotFound;
}

static bool g32x_markers(NSData *data) {
    return has_marker(data, "Kuycon G32X") && has_marker(data, "RTD2738");
}

static bool varied_sample(const uint8_t *data, size_t size) {
    for (size_t i = 1; i < size; ++i) if (data[i] != data[0]) return true;
    return false;
}

#endif
