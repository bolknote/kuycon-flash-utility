#ifndef G32X_UTEST_H
#define G32X_UTEST_H

#include <inttypes.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

typedef void (*UtestFn)(void);

typedef struct {
    const char *suite;
    const char *name;
    UtestFn fn;
} UtestCase;

enum { UTEST_MAX_CASES = 512 };

static UtestCase utest_cases[UTEST_MAX_CASES];
static size_t utest_case_count = 0;
static int utest_current_failed = 0;
static const char *utest_current_suite = "";
static const char *utest_current_name = "";
static size_t utest_assertions = 0;

static inline void utest_register(const char *suite, const char *name, UtestFn fn) {
    if (utest_case_count >= UTEST_MAX_CASES) {
        fprintf(stderr, "utest: exceeded max test count (%d)\n", UTEST_MAX_CASES);
        abort();
    }
    utest_cases[utest_case_count++] = (UtestCase){suite, name, fn};
}

static inline double utest_now_ms(void) {
    struct timespec t;
    clock_gettime(CLOCK_MONOTONIC, &t);
    return (double)t.tv_sec * 1000.0 + (double)t.tv_nsec / 1e6;
}

#define UTEST(suite_name, test_name)                                           \
    static void utest_fn_##suite_name##_##test_name(void);                     \
    __attribute__((constructor)) static void                                   \
    utest_reg_##suite_name##_##test_name(void) {                               \
        utest_register(#suite_name, #test_name,                                \
                       utest_fn_##suite_name##_##test_name);                   \
    }                                                                          \
    static void utest_fn_##suite_name##_##test_name(void)

#define UT_FAIL(fmt, ...)                                                      \
    do {                                                                       \
        fprintf(stderr, "  FAIL %s.%s (%s:%d): " fmt "\n",                     \
                utest_current_suite, utest_current_name, __FILE__, __LINE__,   \
                ##__VA_ARGS__);                                                \
        utest_current_failed = 1;                                              \
        return;                                                                \
    } while (0)

#define UT_ASSERT(cond)                                                        \
    do {                                                                       \
        ++utest_assertions;                                                    \
        if (!(cond)) UT_FAIL("assertion failed: %s", #cond);                   \
    } while (0)

#define UT_ASSERT_EQ_INT(actual, expected)                                     \
    do {                                                                       \
        ++utest_assertions;                                                    \
        long long _a = (long long)(actual);                                    \
        long long _e = (long long)(expected);                                  \
        if (_a != _e)                                                          \
            UT_FAIL("%s == %lld, expected %lld", #actual, _a, _e);             \
    } while (0)

#define UT_ASSERT_EQ_U64(actual, expected)                                     \
    do {                                                                       \
        ++utest_assertions;                                                    \
        uint64_t _a = (uint64_t)(actual);                                      \
        uint64_t _e = (uint64_t)(expected);                                    \
        if (_a != _e)                                                          \
            UT_FAIL("%s == %" PRIu64 ", expected %" PRIu64, #actual, _a, _e);  \
    } while (0)

#define UT_ASSERT_EQ_HEX(actual, expected)                                     \
    do {                                                                       \
        ++utest_assertions;                                                    \
        uint64_t _a = (uint64_t)(actual);                                      \
        uint64_t _e = (uint64_t)(expected);                                    \
        if (_a != _e)                                                          \
            UT_FAIL("%s == 0x%" PRIx64 ", expected 0x%" PRIx64, #actual, _a,   \
                    _e);                                                       \
    } while (0)

#define UT_ASSERT_STR_EQ(actual, expected)                                     \
    do {                                                                       \
        ++utest_assertions;                                                    \
        const char *_a = (actual);                                             \
        const char *_e = (expected);                                           \
        if (!_a || !_e || strcmp(_a, _e) != 0)                                 \
            UT_FAIL("%s == \"%s\", expected \"%s\"", #actual,                  \
                    _a ? _a : "(null)", _e ? _e : "(null)");                   \
    } while (0)

#define UT_ASSERT_STR_CONTAINS(haystack, needle)                               \
    do {                                                                       \
        ++utest_assertions;                                                    \
        const char *_h = (haystack);                                           \
        const char *_n = (needle);                                             \
        if (!_h || !_n || strstr(_h, _n) == NULL)                              \
            UT_FAIL("\"%s\" does not contain \"%s\"", _h ? _h : "(null)",      \
                    _n ? _n : "(null)");                                       \
    } while (0)

#define UT_ASSERT_MEM_EQ(actual, expected, len)                                \
    do {                                                                       \
        ++utest_assertions;                                                    \
        if ((len) > 0 && memcmp((actual), (expected), (len)) != 0)             \
            UT_FAIL("memory mismatch for %s (%zu bytes)", #actual,             \
                    (size_t)(len));                                            \
    } while (0)

#define UT_ASSERT_NULL(ptr)                                                    \
    do {                                                                       \
        ++utest_assertions;                                                    \
        if ((ptr) != NULL) UT_FAIL("%s is not NULL", #ptr);                    \
    } while (0)

#define UT_ASSERT_NOT_NULL(ptr)                                                \
    do {                                                                       \
        ++utest_assertions;                                                    \
        if ((ptr) == NULL) UT_FAIL("%s is NULL", #ptr);                        \
    } while (0)

static inline int utest_run(int argc, const char *argv[]) {
    const char *filter = NULL;
    for (int i = 1; i < argc; ++i) {
        if (strcmp(argv[i], "--filter") == 0 && i + 1 < argc) {
            filter = argv[++i];
        } else if (strcmp(argv[i], "--list") == 0) {
            for (size_t j = 0; j < utest_case_count; ++j)
                printf("%s.%s\n", utest_cases[j].suite, utest_cases[j].name);
            return 0;
        }
    }
    size_t ran = 0, passed = 0, failed = 0;
    double total_start = utest_now_ms();
    for (size_t i = 0; i < utest_case_count; ++i) {
        char full[256];
        snprintf(full, sizeof(full), "%s.%s", utest_cases[i].suite,
                 utest_cases[i].name);
        if (filter && strstr(full, filter) == NULL) continue;
        ++ran;
        utest_current_failed = 0;
        utest_current_suite = utest_cases[i].suite;
        utest_current_name = utest_cases[i].name;
        double start = utest_now_ms();
        utest_cases[i].fn();
        double elapsed = utest_now_ms() - start;
        if (utest_current_failed) {
            ++failed;
        } else {
            ++passed;
            printf("  PASS %s (%.1f ms)\n", full, elapsed);
        }
    }
    printf("Summary: %zu/%zu passed, %zu failed, %zu assertions (%.1f ms)\n",
           passed, ran, failed, utest_assertions, utest_now_ms() - total_start);
    return failed ? 1 : 0;
}

#define UTEST_MAIN()                                                           \
    int main(int argc, const char *argv[]) { return utest_run(argc, argv); }

#endif
