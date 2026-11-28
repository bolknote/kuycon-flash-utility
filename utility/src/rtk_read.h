#ifndef G32X_RTK_READ_H
#define G32X_RTK_READ_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include "rtk_sfdp.h"

/* All transport addresses are seven-bit. This library has no flash-write API. */
#define RTK_ISP_ADDRESS 0x4a
#define RTK_MAX_CHUNK 256
#define RTK_MAX_CAPACITY 0x1000000u

typedef struct {
    void *context;
    int (*read)(void *, uint8_t reg, uint8_t *data, size_t length);
    int (*write)(void *, uint8_t reg, uint8_t value);
    uint64_t (*now_ms)(void *);
    void (*sleep_ms)(void *, unsigned);
    bool (*cancelled)(void *);
} RtkIO;

typedef struct {
    RtkIO io;
    bool entry_attempted;
    bool recover_attempted;
    bool entered;
    bool reset_attempted;
    bool reset_confirmed;
    bool cleaning_up;
    uint8_t initial_mode;
    uint8_t entered_mode;
    char error[256];
    char cleanup_error[256];
} RtkSession;

typedef struct {
    uint8_t jedec[3];
    uint32_t capacity;
    const char *family;
} RtkFlash;

typedef int (*RtkDataSink)(void *, uint32_t offset, const uint8_t *, size_t);

void rtk_init(RtkSession *, RtkIO);
int rtk_probe(RtkSession *, uint8_t *mode);
int rtk_enter(RtkSession *);
int rtk_identify(RtkSession *, RtkFlash *);
int rtk_read_sfdp(RtkSession *, RtkSfdpInfo *);
int rtk_read_region(RtkSession *, uint32_t offset, uint32_t length,
                    size_t chunk, RtkDataSink, void *);
/* Cleanup ignores cancellation. It runs even after an uncertain entry write. */
int rtk_finish(RtkSession *);
/* After an explicit reset attempt, initialize a fresh session before entering ISP. */
int rtk_recover(RtkSession *);
uint32_t rtk_capacity(const uint8_t jedec[3], const char **family);

#endif
