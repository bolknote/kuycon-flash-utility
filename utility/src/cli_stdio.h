#ifndef G32X_CLI_STDIO_H
#define G32X_CLI_STDIO_H

#import <Foundation/Foundation.h>
#include <dispatch/dispatch.h>
#include <errno.h>
#include <poll.h>
#include <pthread.h>
#include <signal.h>
#include <stdatomic.h>
#include <unistd.h>

_Static_assert(ATOMIC_INT_LOCK_FREE == 2, "The signal flag must be lock-free.");
static _Atomic int interrupted;

#ifdef G32X_TESTING
static bool test_skip_sigaction;
static void (*test_before_console_write_fn)(int fd);
#endif

static void stop_signal(int sig) { (void)sig; interrupted = 1; }

static void install_signal_handlers(void) {
#ifdef G32X_TESTING
    if (test_skip_sigaction) return;
#endif
    struct sigaction action = {.sa_handler = stop_signal};
    sigemptyset(&action.sa_mask);
    sigaction(SIGINT, &action, NULL);
    sigaction(SIGTERM, &action, NULL);
    sigaction(SIGHUP, &action, NULL);
    action.sa_handler = SIG_IGN;
    sigaction(SIGPIPE, &action, NULL);
    /* Handle file size limits as I/O errors so ISP cleanup still runs. */
    sigaction(SIGXFSZ, &action, NULL);
}

static void check_interrupted(void) {
    if (interrupted) @throw @"Interrupted.";
}

typedef struct {
    bool (^operation)(void);
    dispatch_semaphore_t done;
    bool success;
} ConsoleTask;

static void *perform_console_io(void *context) {
    ConsoleTask *task = context;
    task->success = task->operation();
    dispatch_semaphore_signal(task->done);
    return NULL;
}

/* A competing reader or writer can consume readiness between poll and I/O.
 * Run only console syscalls on a cancellable worker. Joining it keeps buffers
 * alive and leaves the inherited file description and its flags untouched. */
static bool run_console_io(bool bounded_notice, bool (^operation)(void)) {
    if (!bounded_notice && interrupted) return false;
    ConsoleTask task = {.operation = operation, .done = dispatch_semaphore_create(0)};
    pthread_t worker;
    if (pthread_create(&worker, NULL, perform_console_io, &task)) return false;

    int64_t interval = (bounded_notice ? 500 : 50) * (int64_t)NSEC_PER_MSEC;
    bool finished;
    do {
        finished = dispatch_semaphore_wait(task.done, dispatch_time(DISPATCH_TIME_NOW, interval)) == 0;
    } while (!finished && !bounded_notice && !interrupted);
    if (!finished) pthread_cancel(worker);
    pthread_join(worker, NULL);
    return finished && task.success && (bounded_notice || !interrupted);
}

/* Inherited descriptors may already be nonblocking. Both poll and the
 * following read/write are cancellation points on the worker. */
static bool retry_console_io(int fd, short events) {
    if (errno == EINTR) return true;
    if (errno != EAGAIN && errno != EWOULDBLOCK) return false;
    struct pollfd p = {.fd = fd, .events = events};
    int rc;
    do { rc = poll(&p, 1, -1); } while (rc < 0 && errno == EINTR);
    return rc > 0 && !(p.revents & POLLNVAL);
}

static bool write_cli_output(int fd, NSData *data, bool bounded_notice) {
    if (!data) return false;
    return run_console_io(bounded_notice, ^bool {
        const uint8_t *bytes = data.bytes;
        size_t left = data.length;
        while (left && (bounded_notice || !interrupted)) {
#ifdef G32X_TESTING
            if (test_before_console_write_fn) test_before_console_write_fn(fd);
#endif
            ssize_t n = write(fd, bytes, left);
            if (n > 0) {
                bytes += n;
                left -= (size_t)n;
            } else if (n == 0 || !retry_console_io(fd, POLLOUT)) {
                return false;
            }
        }
        return left == 0;
    });
}

static bool print_cli_text(int fd, NSString *message) {
    return write_cli_output(fd, [message dataUsingEncoding:NSUTF8StringEncoding], false);
}

/* Diagnostics and confirmations of an already completed operation have a
 * bounded delivery time even if the consumer stops reading. */
static void print_cli_notice(int fd, NSString *message) {
    write_cli_output(fd, [message dataUsingEncoding:NSUTF8StringEncoding], true);
}

static void require_stdout(NSString *message, NSString *error, int *exit_code) {
    if (!print_cli_text(STDOUT_FILENO, message)) {
        check_interrupted();
        *exit_code = 6;
        @throw error;
    }
    check_interrupted();
}

static void print_session_diagnostics(NSDictionary *report) {
    NSMutableString *text = [NSMutableString string];
    if (report[@"error"]) [text appendFormat:@"Error: %@\n", report[@"error"]];
    if (report[@"trace_error"]) [text appendFormat:@"%@\n", report[@"trace_error"]];
    if (report[@"cleanup_error"]) [text appendFormat:@"%@\n", report[@"cleanup_error"]];
    else if ([report[@"entry_attempted"] boolValue] && [report[@"reset_confirmed"] boolValue])
        [text appendString:@"Normal mode confirmed.\n"];
    if (text.length) print_cli_notice(STDERR_FILENO, text);
}

#endif
