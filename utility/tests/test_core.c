#include "rtk_read.h"
#include <assert.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

typedef struct {
    uint8_t regs[256], id[3];
    uint64_t time;
    unsigned reads, writes, fifo_reads, id_commands, resets, entries;
    uint32_t cursor;
    bool dummy, cancel, entry_error, never_enter, id_unstable, id_busy;
    bool reset_error, reset_stuck, probe_error, fifo_error;
    unsigned cancel_at;
} Mock;

static uint8_t pattern(uint32_t p) {
    return (uint8_t)((p * 17u) ^ (p >> 8) ^ (p >> 16) ^ 0xa5u);
}
static int mock_read(void *context, uint8_t reg, uint8_t *out, size_t length) {
    Mock *m = context;
    ++m->reads; ++m->time;
    if (m->probe_error && reg == 0x6f) return -1;
    if (reg == 0x70) {
        ++m->fifo_reads;
        if (m->cancel_at && m->fifo_reads >= m->cancel_at) m->cancel = true;
        if (m->fifo_error && m->fifo_reads == 4) return -1;
        for (size_t i = 0; i < length; ++i) {
            if (m->dummy) { out[i] = 0xcc; m->dummy = false; }
            else out[i] = pattern(m->cursor & 0x1fffffu);
            m->cursor = (m->cursor + 1u) & 0xffffffu;
        }
    } else if (reg >= 0x67 && reg <= 0x69) {
        assert(length == 1);
        out[0] = m->id[reg - 0x67];
        if (m->id_unstable && m->id_commands == 2 && reg == 0x69) out[0] ^= 1;
    } else {
        assert(length == 1);
        out[0] = m->regs[reg];
    }
    return 0;
}
static int mock_write(void *context, uint8_t reg, uint8_t value) {
    Mock *m = context;
    ++m->writes; ++m->time;
    /* Independent hardware-side contract: no storage mutation can be sent. */
    assert(reg != 0x70 && reg != 0x6d && reg != 0x62 && reg != 0x63);
    switch (reg) {
        case 0x6f:
            assert(value == 0x81); ++m->entries;
            if (!m->never_enter) m->regs[reg] = value;
            if (m->entry_error) return -1;
            break;
        case 0xee:
            assert(value & 2); ++m->resets;
            if (!m->reset_stuck) m->regs[0x6f] = 0x10;
            if (m->reset_error) return -1;
            break;
        case 0x60:
            assert(value == 0x46 || value == 0x47);
            m->regs[reg] = (uint8_t)(m->id_busy ? value : (value & 0xfe));
            break;
        case 0x61:
            assert(value == 0x9f); ++m->id_commands; m->regs[reg] = value; break;
        case 0x64: case 0x65: case 0x66:
            m->regs[reg] = value;
            if (reg == 0x66) {
                m->cursor = ((uint32_t)m->regs[0x64] << 16) |
                            ((uint32_t)m->regs[0x65] << 8) | m->regs[0x66];
                m->dummy = true;
            }
            break;
        case 0x6a: assert(value == 3); m->regs[reg] = value; break;
        case 0x6c: assert(!(value & 0xc0)); m->regs[reg] = value; break;
        default: assert(0 && "Unexpected I2C write");
    }
    return 0;
}
static uint64_t now(void *context) { return ((Mock *)context)->time; }
static void delay(void *context, unsigned ms) { ((Mock *)context)->time += ms; }
static bool cancelled(void *context) { return ((Mock *)context)->cancel; }
static void setup(Mock *m, RtkSession *s) {
    memset(m, 0, sizeof(*m));
    m->regs[0x6f] = 0x10; m->regs[0x6c] = 0xe5;
    m->id[0] = 0xc2; m->id[1] = 0x20; m->id[2] = 0x15;
    rtk_init(s, (RtkIO){m, mock_read, mock_write, now, delay, cancelled});
}
typedef struct { uint32_t start, count; } Sink;
static int sink(void *context, uint32_t offset, const uint8_t *bytes, size_t n) {
    Sink *s = context;
    assert(offset == s->start + s->count);
    for (size_t i = 0; i < n; ++i) assert(bytes[i] == pattern((offset + (uint32_t)i) & 0x1fffffu));
    s->count += (uint32_t)n;
    return 0;
}
static int failing_sink(void *context, uint32_t offset, const uint8_t *bytes, size_t n) {
    (void)context; (void)offset; (void)bytes; (void)n; return -1;
}

int main(void) {
    Mock m; RtkSession s; RtkFlash f; uint8_t mode;
    setup(&m, &s);
    assert(!rtk_probe(&s, &mode) && mode == 0x10 && m.writes == 0);
    puts("PASS passive probe does not write");

    setup(&m, &s); m.probe_error = true;
    assert(rtk_enter(&s) && !s.entry_attempted && !m.writes);
    assert(!rtk_finish(&s) && !m.writes);
    setup(&m, &s); m.regs[0x6f] = 0xff;
    assert(rtk_enter(&s) && !m.writes);
    setup(&m, &s); m.regs[0x6f] = 0x81;
    assert(rtk_enter(&s) && !m.writes);
    puts("PASS failed/FF/already-ISP probes never send entry or reset");

    setup(&m, &s);
    assert(!rtk_enter(&s) && s.entered && m.entries == 1);
    assert(!rtk_identify(&s, &f) && f.capacity == 0x200000 && m.id_commands == 3);
    assert(!rtk_finish(&s) && s.reset_confirmed && m.resets == 1);
    assert(!rtk_finish(&s) && m.resets == 1);
    puts("PASS ID repeated three times; successful and idempotent reset");

    setup(&m, &s); m.entry_error = true;
    assert(rtk_enter(&s) && s.entry_attempted);
    char original[256]; memcpy(original, s.error, sizeof(original));
    assert(!rtk_finish(&s) && m.resets == 1 && !strcmp(original, s.error));
    puts("PASS uncertain entry write still triggers cleanup, preserves original error");

    setup(&m, &s); m.never_enter = true;
    assert(rtk_enter(&s) && m.time >= 1500 && !s.entered);
    assert(!rtk_finish(&s));
    setup(&m, &s); assert(!rtk_enter(&s)); m.id_busy = true;
    assert(rtk_identify(&s, &f) && m.time >= 1500);
    assert(!rtk_finish(&s));
    puts("PASS finite ISP-entry and SPI busy timeouts");

    setup(&m, &s); assert(!rtk_enter(&s)); m.id_unstable = true;
    assert(rtk_identify(&s, &f)); assert(!rtk_finish(&s));
    setup(&m, &s); assert(!rtk_enter(&s)); memset(m.id, 0xff, 3);
    assert(rtk_identify(&s, &f)); assert(!rtk_finish(&s));
    const uint8_t unknown[] = {0x7a,0x40,0x15}, too_big[] = {0xef,0x40,0x19};
    assert(rtk_capacity(unknown, NULL) == 0 && rtk_capacity(too_big, NULL) == 0);
    puts("PASS unstable/invalid ID rejected; unknown density is not guessed");

    const uint32_t offsets[] = {0, 1, 4095, 65535, 0x1ff001};
    const size_t chunks[] = {1, 16, 128, 256};
    for (size_t i = 0; i < sizeof(offsets)/sizeof(offsets[0]); ++i)
        for (size_t j = 0; j < sizeof(chunks)/sizeof(chunks[0]); ++j) {
            setup(&m, &s); assert(!rtk_enter(&s));
            Sink out = {.start = offsets[i]};
            assert(!rtk_read_region(&s, out.start, 7001, chunks[j], sink, &out));
            assert(out.count == 7001 && m.regs[0x6c] == 0x25);
            assert(!rtk_finish(&s));
        }
    puts("PASS exact bytes at address zero, page/sector/bank boundaries, varied chunk sizes");

    setup(&m, &s); assert(!rtk_enter(&s));
    Sink full = {0};
    assert(!rtk_read_region(&s, 0, 0x200000, 16, sink, &full) && full.count == 0x200000);
    full.count = 0;
    assert(!rtk_read_region(&s, 0, 0x200000, 16, sink, &full) && full.count == 0x200000);
    assert(!rtk_finish(&s));
    puts("PASS two complete 2 MiB reads, no storage mutation commands");

    setup(&m, &s); assert(!rtk_enter(&s)); m.fifo_error = true;
    Sink out = {0};
    assert(rtk_read_region(&s, 0, 8192, 16, sink, &out));
    assert(m.fifo_reads == 4 && out.count == 32); assert(!rtk_finish(&s));
    puts("PASS FIFO error aborts without blind retry or skipped bytes");

    setup(&m, &s); assert(!rtk_enter(&s)); m.cancel_at = 20; out.count = 0;
    assert(rtk_read_region(&s, 0, 8192, 16, sink, &out));
    assert(m.cancel && out.count < 8192); assert(!rtk_finish(&s) && m.resets == 1);
    puts("PASS cancellation stops reading and does not suppress reset");

    setup(&m, &s); assert(!rtk_enter(&s));
    assert(rtk_read_region(&s, 0, 100, 16, failing_sink, NULL));
    assert(!rtk_finish(&s));
    setup(&m, &s); assert(!rtk_enter(&s)); unsigned writes = m.writes;
    assert(rtk_read_region(&s, 0, 100, 0, sink, &out));
    assert(rtk_read_region(&s, 0xffffff, 2, 16, sink, &out));
    assert(rtk_read_region(&s, 0, 0, 16, sink, &out));
    assert(writes == m.writes); assert(!rtk_finish(&s));
    puts("PASS file-sink failure and invalid ranges fail safely");

    setup(&m, &s); assert(!rtk_enter(&s)); m.reset_error = true;
    assert(!rtk_finish(&s) && s.reset_confirmed);
    setup(&m, &s); assert(!rtk_enter(&s)); m.reset_stuck = true;
    assert(rtk_finish(&s) && !s.reset_confirmed && s.cleanup_error[0]);
    puts("PASS reset NACK handled by readback; unconfirmed recovery is not success");

    setup(&m, &s); assert(rtk_recover(&s) && m.resets == 0);
    setup(&m, &s); m.regs[0x6f] = 0x81;
    assert(!rtk_recover(&s) && m.resets == 1 && !m.entries);
    puts("PASS explicit recovery only resets a confirmed pre-existing ISP session");
    puts("All protocol tests passed (ASan + UBSan).");
    return 0;
}
