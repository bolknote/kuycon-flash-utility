#include "rtk_read.h"
#include "rtk_fifo.h"
#include <stdarg.h>
#include <stdio.h>
#include <string.h>

static int fail(RtkSession *s, const char *format, ...) {
    va_list args;
    va_start(args, format);
    vsnprintf(s->error, sizeof(s->error), format, args);
    va_end(args);
    return -1;
}

static int check_cancel(RtkSession *s) {
    if (!s->cleaning_up && s->io.cancelled && s->io.cancelled(s->io.context))
        return fail(s, "Interrupted; attempting to leave ISP.");
    return 0;
}

static int read_bytes(RtkSession *s, uint8_t reg, uint8_t *p, size_t n) {
    if (check_cancel(s)) return -1;
    if (!p || n == 0 || n > RTK_MAX_CHUNK)
        return fail(s, "Invalid read length.");
    if (s->io.read(s->io.context, reg, p, n))
        return fail(s, "I2C read failed at register %02X, length %zu.", reg, n);
    return check_cancel(s);
}

static int read_reg(RtkSession *s, uint8_t reg, uint8_t *value) {
    return read_bytes(s, reg, value, 1);
}

/* This is the only path to transport.write. Fail closed for every other write.
 * No WREN, WRSR, unlock, page program, erase, or FIFO write can pass this gate.
 */
static int write_checked(RtkSession *s, uint8_t reg, uint8_t value) {
    if (check_cancel(s)) return -1;
    bool allowed = false;
    if (reg == 0x6f && value == 0x81 && s->entry_attempted && !s->entered)
        allowed = true;
    if (s->cleaning_up && (s->entry_attempted || s->recover_attempted) && reg == 0xee && (value & 2))
        allowed = true;
    if (s->entered && !s->cleaning_up) {
        switch (reg) {
            case 0x60: allowed = value == 0x46 || value == 0x47 || value == 0x5e || value == 0x5f; break;
            case 0x61: allowed = value == 0x9f || value == 0x5a; break;
            case 0x64: case 0x65: case 0x66: allowed = true; break;
            case 0x6a: allowed = value == 0x03; break;
            case 0x6c: allowed = (value & 0xc0) == 0; break;
            default: break;
        }
    }
    if (!allowed)
        return fail(s, "Read-only policy rejected register %02X = %02X.", reg, value);
    if (s->io.write(s->io.context, reg, value))
        return fail(s, "I2C write failed at control register %02X.", reg);
    return 0;
}

static int wait_bits(RtkSession *s, uint8_t reg, uint8_t mask,
                     uint8_t wanted, unsigned timeout) {
    uint64_t start = s->io.now_ms(s->io.context);
    for (;;) {
        uint8_t v;
        if (read_reg(s, reg, &v)) return -1;
        if (v == 0xff) return fail(s, "Register %02X returned FF; not a valid completion.", reg);
        if ((v & mask) == wanted) {
            if (reg == 0x6f && wanted == 0x80) s->entered_mode = v;
            return 0;
        }
        if (s->io.now_ms(s->io.context) - start >= timeout)
            return fail(s, "Timeout: register %02X, mask %02X, wanted %02X, got %02X.",
                        reg, mask, wanted, v);
        s->io.sleep_ms(s->io.context, 5);
    }
}

void rtk_init(RtkSession *s, RtkIO io) {
    memset(s, 0, sizeof(*s));
    s->io = io;
}

int rtk_probe(RtkSession *s, uint8_t *mode) {
    if (!mode) return fail(s, "Invalid probe output pointer.");
    uint8_t a, b, c;
    if (read_reg(s, 0x6f, &a) || read_reg(s, 0x6f, &b) || read_reg(s, 0x6f, &c))
        return -1;
    if (a == 0xff || a != b || b != c)
        return fail(s, "ISP register is invalid or unstable: %02X %02X %02X.", a, b, c);
    *mode = a;
    return 0;
}

int rtk_enter(RtkSession *s) {
    if (s->entered || s->entry_attempted || s->recover_attempted)
        return fail(s, "Session already used.");
    if (rtk_probe(s, &s->initial_mode)) return -1;
    if (s->initial_mode & 0x80)
        return fail(s, "Display is already in ISP. Use the explicit recover command first.");
    /* Mark BEFORE issuing a write: the device may accept it even if the host
     * reports a transport error. The caller must always run rtk_finish(). */
    if (check_cancel(s)) return -1;
    s->entry_attempted = true;
    if (write_checked(s, 0x6f, 0x81) || wait_bits(s, 0x6f, 0x80, 0x80, 1500))
        return -1;
    s->entered = true;
    return 0;
}

uint32_t rtk_capacity(const uint8_t id[3], const char **family) {
    const char *f = NULL;
    /* JEDEC density encoding is used only for these identified SPI NOR families.
     * Unknown manufacturers/types are never treated as "2 MiB like the BIN".
     * Sources: flashrom flashchips/{winbond,macronix,gigadevice}.c + flashchips.h.
     */
    if (id[0] == 0xef && id[1] == 0x40) f = "Winbond W25Q .V family";
    if (id[0] == 0xc2 && id[1] == 0x20) f = "Macronix MX25 family";
    if (id[0] == 0xc8 && id[1] == 0x40) f = "GigaDevice GD25Q family";
    if (family) *family = f;
    if (!f || id[2] < 0x13 || id[2] > 0x18) return 0;
    return UINT32_C(1) << id[2];
}

static int read_id_once(RtkSession *s, uint8_t id[3]) {
    if (write_checked(s, 0x60, 0x46) || write_checked(s, 0x61, 0x9f) ||
        write_checked(s, 0x60, 0x47) || wait_bits(s, 0x60, 1, 0, 1500))
        return -1;
    for (unsigned i = 0; i < 3; ++i)
        if (read_reg(s, (uint8_t)(0x67 + i), &id[i])) return -1;
    return 0;
}

int rtk_identify(RtkSession *s, RtkFlash *flash) {
    if (!s->entered) return fail(s, "ISP entry has not been confirmed.");
    if (!flash) return fail(s, "Invalid identify output pointer.");
    memset(flash, 0, sizeof(*flash));
    if (read_id_once(s, flash->jedec)) return -1;
    for (unsigned attempt = 0; attempt < 2; ++attempt) {
        uint8_t again[3];
        if (read_id_once(s, again)) return -1;
        if (memcmp(flash->jedec, again, 3))
            return fail(s, "JEDEC ID changed between reads.");
    }
    const uint8_t *id = flash->jedec;
    if (id[0] == 0 || id[0] == 0xff || id[0] == 0x7f ||
        (id[0] == id[1] && id[1] == id[2]))
        return fail(s, "Invalid JEDEC ID: %02X %02X %02X.", id[0], id[1], id[2]);
    flash->capacity = rtk_capacity(id, &flash->family);
    return 0;
}

static int read_sfdp_pair(void *context, uint32_t address, uint8_t pair[2]) {
    RtkSession *s = context;
    if (write_checked(s, 0x60, 0x5e) || write_checked(s, 0x61, 0x5a) ||
        write_checked(s, 0x64, (uint8_t)(address >> 16)) ||
        write_checked(s, 0x65, (uint8_t)(address >> 8)) ||
        write_checked(s, 0x66, (uint8_t)address) || write_checked(s, 0x60, 0x5f) ||
        wait_bits(s, 0x60, 1, 0, 1500))
        return -1;
    uint8_t dummy;
    return read_reg(s, 0x67, &dummy) || read_reg(s, 0x68, &pair[0]) ||
           read_reg(s, 0x69, &pair[1]) ? -1 : 0;
}

int rtk_read_sfdp(RtkSession *s, RtkSfdpInfo *out) {
    if (!s->entered) return fail(s, "ISP entry has not been confirmed.");
    s->error[0] = 0;
    if (rtk_sfdp_read(read_sfdp_pair, s, out)) {
        if (!s->error[0]) return fail(s, "Invalid or unreadable SFDP table.");
        return -1;
    }
    return 0;
}

int rtk_read_region(RtkSession *s, uint32_t offset, uint32_t length,
                    size_t chunk, RtkDataSink sink, void *context) {
    if (!s->entered) return fail(s, "ISP entry has not been confirmed.");
    if (!sink || chunk == 0 || chunk > RTK_MAX_CHUNK || length == 0 ||
        offset >= RTK_MAX_CAPACITY || length > RTK_MAX_CAPACITY - offset)
        return fail(s, "Invalid flash read range or chunk size.");
    uint8_t control;
    if (read_reg(s, 0x6c, &control)) return -1;
    if (control == 0xff)
        return fail(s, "Control register 6C returned FF; refusing to modify.");
    uint8_t data[RTK_MAX_CHUNK];
    for (uint32_t done = 0; done < length;) {
        /* Restart each 4 KiB range, including the documented one-byte pipeline
         * offset. This bounds the effect of a failed FIFO transfer. Failed
         * transfers abort; they are never blindly retried at an advanced cursor.
         */
        uint32_t count = length - done;
        if (count > 4096) count = 4096;
        uint32_t p = (offset + done - 1u) & 0xffffffu;
        if (write_checked(s, 0x64, (uint8_t)(p >> 16)) ||
            write_checked(s, 0x65, (uint8_t)(p >> 8)) ||
            write_checked(s, 0x66, (uint8_t)p) ||
            write_checked(s, 0x6a, 3) || write_checked(s, 0x6c, control & 0x3f))
            return -1;
        uint8_t dummy;
        if (read_reg(s, 0x70, &dummy)) return -1;
        for (uint32_t n = 0; n < count;) {
            size_t amount = rtk_fifo_chunk(count - n, chunk);
            if (read_bytes(s, 0x70, data, amount)) return -1;
            if (sink(context, offset + done + n, data, amount))
                return fail(s, "Dump consumer failed at offset %06X.", offset + done + n);
            n += (uint32_t)amount;
        }
        done += count;
    }
    return 0;
}

static int reset_and_check(RtkSession *s) {
    uint8_t ee = 0;
    /* The original engine writes literal EE=02. Preserve readable bits when
     * possible, otherwise use that documented value rather than skip recovery. */
    if (s->io.read(s->io.context, 0xee, &ee, 1) || ee == 0xff) ee = 0;
    s->reset_attempted = true;
    int write_result = write_checked(s, 0xee, ee | 2);
    bool retry_reset_needed = (write_result != 0);
    s->io.sleep_ms(s->io.context, 500);
    uint64_t start = s->io.now_ms(s->io.context);
    unsigned stable = 0;
    uint8_t last_mode = 0xff;
    for (;;) {
        uint8_t mode = 0xff;
        if (s->io.read(s->io.context, 0x6f, &mode, 1) == 0 && mode != 0xff) {
            if (!(mode & 0x80)) {
                if (stable == 0 || mode == last_mode) {
                    last_mode = mode;
                    if (++stable >= 3) {
                        s->reset_confirmed = true;
                        s->entered = false;
                        return 0;
                    }
                } else {
                    last_mode = mode;
                    stable = 1;
                }
                if (s->io.now_ms(s->io.context) - start >= 10000) break;
                s->io.sleep_ms(s->io.context, 5);
                continue;
            }
            stable = 0;
            if (retry_reset_needed && s->io.now_ms(s->io.context) - start >= 1000) {
                /* Initial reset write failed (e.g. stale handle before reconnect),
                 * yet the device is still alive in ISP. Retry reset once. */
                retry_reset_needed = false;
                uint8_t retry_ee = 0;
                if (s->io.read(s->io.context, 0xee, &retry_ee, 1) || retry_ee == 0xff)
                    retry_ee = 0;
                write_result = write_checked(s, 0xee, retry_ee | 2);
                s->io.sleep_ms(s->io.context, 500);
                start = s->io.now_ms(s->io.context);
                continue;
            }
        } else {
            stable = 0;
        }
        if (s->io.now_ms(s->io.context) - start >= 10000) break;
        s->io.sleep_ms(s->io.context, 100);
    }
    return fail(s, "Reset %s; normal mode not confirmed. Power-cycle the display if needed.",
                write_result == 0 ? "was sent" : "could not be confirmed");
}

int rtk_finish(RtkSession *s) {
    if (!s->entry_attempted || s->reset_confirmed) return 0;
    char original[sizeof(s->error)];
    memcpy(original, s->error, sizeof(original));
    s->cleaning_up = true;
    int result = reset_and_check(s);
    s->cleaning_up = false;
    if (result) snprintf(s->cleanup_error, sizeof(s->cleanup_error), "%s", s->error);
    memcpy(s->error, original, sizeof(s->error));
    return result;
}

int rtk_recover(RtkSession *s) {
    if (s->entered || s->entry_attempted || s->recover_attempted)
        return fail(s, "Session already used.");
    uint8_t mode;
    if (rtk_probe(s, &mode)) return -1;
    if (!(mode & 0x80)) return fail(s, "Display is not in ISP; no reset was sent.");
    s->initial_mode = mode;
    s->recover_attempted = true;
    s->cleaning_up = true;
    int result = reset_and_check(s);
    s->cleaning_up = false;
    return result;
}
