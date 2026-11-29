#include "utest.h"
#include "../src/rtk_read.c"

typedef struct {
    uint8_t regs[256], id[3];
    uint64_t time;
    unsigned reads, writes, fifo_reads, id_commands, resets, entries;
    uint32_t cursor;
    bool dummy, cancel, entry_error, never_enter, id_unstable, id_busy;
    bool reset_error, reset_stuck, probe_error, fifo_error;
    bool reset_first_fails_and_stays_isp;
    bool ee_read_error, ee_read_ff;
    bool osc_non_isp;
    bool wait_ff_on_enter, wait_ff_on_id;
    bool fail_write_on_reg;
    uint8_t fail_write_reg;
    unsigned fail_read_at;
    unsigned fail_write_at;
    unsigned reset_glitch_reads;
    unsigned cancel_at;
    uint8_t last_ee_written;
} Mock;

static uint8_t pattern(uint32_t p) {
    return (uint8_t)((p * 17u) ^ (p >> 8) ^ (p >> 16) ^ 0xa5u);
}

static int mock_read(void *context, uint8_t reg, uint8_t *out, size_t length) {
    Mock *m = context;
    ++m->reads;
    ++m->time;
    if (m->fail_read_at && m->reads == m->fail_read_at) return -1;
    if (m->probe_error && reg == 0x6f) return -1;
    if (reg == 0xee) {
        if (m->ee_read_error) return -1;
        out[0] = m->ee_read_ff ? 0xff : m->regs[0xee];
        return 0;
    }
    if (reg == 0x6f && m->wait_ff_on_enter && m->entries > 0) {
        out[0] = 0xff;
        return 0;
    }
    if (reg == 0x60 && m->wait_ff_on_id && m->id_commands > 0) {
        out[0] = 0xff;
        return 0;
    }
    if (reg == 0x6f && m->osc_non_isp && m->resets > 0) {
        out[0] = (uint8_t)(m->reads & 1u);
        return 0;
    }
    if (reg == 0x6f && m->reset_glitch_reads && m->resets > 0) {
        --m->reset_glitch_reads;
        out[0] = 0x00;
        return 0;
    }
    if (reg == 0x70) {
        ++m->fifo_reads;
        if (m->cancel_at && m->fifo_reads >= m->cancel_at) m->cancel = true;
        if (m->fifo_error && m->fifo_reads == 4) return -1;
        for (size_t i = 0; i < length; ++i) {
            if (m->dummy) {
                out[i] = 0xcc;
                m->dummy = false;
            } else {
                out[i] = pattern(m->cursor & 0x1fffffu);
            }
            m->cursor = (m->cursor + 1u) & 0xffffffu;
        }
    } else if (reg >= 0x67 && reg <= 0x69) {
        if (length != 1) return -1;
        if (m->regs[0x61] == 0x5a) {
            static const uint8_t bad_sfdp[16] = {
                'S','F','D','P',0x00,0x01,0x00,0xff, 0x00,0x00,0x01,0x09, 0xff,0xff,0xff,0xff
            };
            uint32_t off = m->cursor + (uint32_t)(reg - 0x68);
            out[0] = (reg == 0x67) ? 0x00 : (off < sizeof(bad_sfdp) ? bad_sfdp[off] : 0xff);
        } else {
            out[0] = m->id[reg - 0x67];
            if (m->id_unstable && m->id_commands == 2 && reg == 0x69) out[0] ^= 1;
        }
    } else {
        if (length != 1) return -1;
        out[0] = m->regs[reg];
    }
    return 0;
}

static int mock_write(void *context, uint8_t reg, uint8_t value) {
    Mock *m = context;
    ++m->writes;
    ++m->time;
    if (m->fail_write_at && m->writes == m->fail_write_at) return -1;
    if (m->fail_write_on_reg && reg == m->fail_write_reg) return -1;
    /* Independent hardware-side contract: no storage mutation can be sent. */
    if (reg == 0x70 || reg == 0x6d || reg == 0x62 || reg == 0x63) abort();
    switch (reg) {
        case 0x6f:
            if (value != 0x81) abort();
            ++m->entries;
            if (!m->never_enter) m->regs[reg] = value;
            if (m->entry_error) return -1;
            break;
        case 0xee:
            if (!(value & 2)) abort();
            ++m->resets;
            m->last_ee_written = value;
            if (m->reset_first_fails_and_stays_isp && m->resets == 1) return -1;
            if (!m->reset_stuck) m->regs[0x6f] = 0x10;
            if (m->reset_error) return -1;
            break;
        case 0x60:
            if (value != 0x46 && value != 0x47 && value != 0x5e && value != 0x5f) abort();
            m->regs[reg] = (uint8_t)(m->id_busy ? value : (value & 0xfe));
            break;
        case 0x61:
            if (value != 0x9f && value != 0x5a) abort();
            if (value == 0x9f) ++m->id_commands;
            m->regs[reg] = value;
            break;
        case 0x64:
        case 0x65:
        case 0x66:
            m->regs[reg] = value;
            if (reg == 0x66) {
                m->cursor = ((uint32_t)m->regs[0x64] << 16) |
                            ((uint32_t)m->regs[0x65] << 8) | m->regs[0x66];
                m->dummy = true;
            }
            break;
        case 0x6a:
            if (value != 3) abort();
            m->regs[reg] = value;
            break;
        case 0x6c:
            if (value & 0xc0) abort();
            m->regs[reg] = value;
            break;
        default:
            abort();
    }
    return 0;
}

static uint64_t now_fn(void *context) { return ((Mock *)context)->time; }
static void delay_fn(void *context, unsigned ms) { ((Mock *)context)->time += ms; }
static bool cancelled_fn(void *context) { return ((Mock *)context)->cancel; }

static void setup(Mock *m, RtkSession *s) {
    memset(m, 0, sizeof(*m));
    m->regs[0x6f] = 0x10;
    m->regs[0x6c] = 0xe5;
    m->regs[0xee] = 0x14;
    m->id[0] = 0xc2;
    m->id[1] = 0x20;
    m->id[2] = 0x15;
    rtk_init(s, (RtkIO){m, mock_read, mock_write, now_fn, delay_fn, cancelled_fn});
}

typedef struct { uint32_t start, count; } Sink;

static int verify_sink(void *context, uint32_t offset, const uint8_t *bytes, size_t n) {
    Sink *s = context;
    if (offset != s->start + s->count) return -1;
    for (size_t i = 0; i < n; ++i) {
        if (bytes[i] != pattern((offset + (uint32_t)i) & 0x1fffffu)) return -1;
    }
    s->count += (uint32_t)n;
    return 0;
}

static int failing_sink(void *context, uint32_t offset, const uint8_t *bytes, size_t n) {
    (void)context; (void)offset; (void)bytes; (void)n;
    return -1;
}

/* --- White-box policy & low-level helper tests --- */

UTEST(policy, read_bytes_rejects_invalid_args_and_cancel) {
    Mock m; RtkSession s;
    uint8_t buf[4];
    setup(&m, &s);
    UT_ASSERT_EQ_INT(read_bytes(&s, 0x6f, NULL, 1), -1);
    UT_ASSERT_EQ_INT(read_bytes(&s, 0x6f, buf, 0), -1);
    UT_ASSERT_EQ_INT(read_bytes(&s, 0x6f, buf, RTK_MAX_CHUNK + 1), -1);
    UT_ASSERT_EQ_U64(m.reads, 0);

    m.cancel = true;
    UT_ASSERT_EQ_INT(read_bytes(&s, 0x6f, buf, 1), -1);
    UT_ASSERT_STR_CONTAINS(s.error, "Interrupted");
    UT_ASSERT_EQ_U64(m.reads, 0);
}

UTEST(policy, write_checked_blocks_all_mutation_and_wrong_state_writes) {
    Mock m; RtkSession s;
    setup(&m, &s);

    /* Before entry: nothing may be written. */
    UT_ASSERT_EQ_INT(write_checked(&s, 0x6f, 0x81), -1);
    UT_ASSERT_EQ_INT(write_checked(&s, 0xee, 0x02), -1);
    UT_ASSERT_EQ_INT(write_checked(&s, 0x60, 0x46), -1);
    UT_ASSERT_EQ_INT(write_checked(&s, 0x61, 0x9f), -1);
    UT_ASSERT_EQ_U64(m.writes, 0);

    /* During entry attempt: only 6F=81 allowed. */
    s.entry_attempted = true;
    UT_ASSERT_EQ_INT(write_checked(&s, 0x6f, 0x80), -1);
    UT_ASSERT_EQ_INT(write_checked(&s, 0x6f, 0xa0), -1);
    UT_ASSERT_EQ_INT(write_checked(&s, 0xee, 0x02), -1);
    UT_ASSERT_EQ_U64(m.writes, 0);

    /* Once entered: strict whitelist only; zero flash mutation commands pass. */
    s.entered = true;
    const uint8_t forbidden_regs[] = {0x62, 0x63, 0x6b, 0x6d, 0x6f, 0x70, 0x71, 0xee, 0xf4, 0xf5};
    for (size_t i = 0; i < sizeof(forbidden_regs); ++i) {
        UT_ASSERT_EQ_INT(write_checked(&s, forbidden_regs[i], 0x02), -1);
        UT_ASSERT_STR_CONTAINS(s.error, "Read-only policy rejected");
    }
    /* Disallowed values on allowed registers: */
    UT_ASSERT_EQ_INT(write_checked(&s, 0x60, 0xb8), -1); /* sector erase */
    UT_ASSERT_EQ_INT(write_checked(&s, 0x60, 0xb9), -1);
    UT_ASSERT_EQ_INT(write_checked(&s, 0x60, 0x68), -1); /* WRSR */
    UT_ASSERT_EQ_INT(write_checked(&s, 0x61, 0x06), -1); /* WREN */
    UT_ASSERT_EQ_INT(write_checked(&s, 0x61, 0x02), -1); /* Page Program */
    UT_ASSERT_EQ_INT(write_checked(&s, 0x61, 0x20), -1); /* Sector Erase */
    UT_ASSERT_EQ_INT(write_checked(&s, 0x61, 0xc7), -1); /* Chip Erase */
    UT_ASSERT_EQ_INT(write_checked(&s, 0x6a, 0x02), -1); /* non-READ opcode */
    UT_ASSERT_EQ_INT(write_checked(&s, 0x6c, 0x40), -1); /* bit 6 set */
    UT_ASSERT_EQ_INT(write_checked(&s, 0x6c, 0x80), -1); /* bit 7 set */
    UT_ASSERT_EQ_INT(write_checked(&s, 0x6c, 0xc0), -1);
    UT_ASSERT_EQ_U64(m.writes, 0);

    /* During cleanup: only EE with bit 1 set is allowed, and cancel is ignored. */
    s.cleaning_up = true;
    m.cancel = true;
    UT_ASSERT_EQ_INT(write_checked(&s, 0xee, 0x00), -1);
    UT_ASSERT_EQ_INT(write_checked(&s, 0x60, 0x46), -1);
    UT_ASSERT_EQ_INT(write_checked(&s, 0xee, 0x02), 0);
    UT_ASSERT_EQ_U64(m.writes, 1);

    /* Cancelled outside cleanup rejects write before hitting transport. */
    s.cleaning_up = false;
    UT_ASSERT_EQ_INT(write_checked(&s, 0x6a, 0x03), -1);
    UT_ASSERT_STR_CONTAINS(s.error, "Interrupted");
    UT_ASSERT_EQ_U64(m.writes, 1);
}

/* --- Probe & Enter tests --- */

UTEST(probe, passive_probe_reads_three_times_without_writing) {
    Mock m; RtkSession s; uint8_t mode = 0;
    setup(&m, &s);
    UT_ASSERT_EQ_INT(rtk_probe(&s, &mode), 0);
    UT_ASSERT_EQ_HEX(mode, 0x10);
    UT_ASSERT_EQ_U64(m.reads, 3);
    UT_ASSERT_EQ_U64(m.writes, 0);
}

UTEST(probe, rejects_read_errors_ff_and_unstable_values) {
    Mock m; RtkSession s; uint8_t mode = 0;
    for (unsigned fail_at = 1; fail_at <= 3; ++fail_at) {
        setup(&m, &s);
        m.fail_read_at = fail_at;
        UT_ASSERT_EQ_INT(rtk_probe(&s, &mode), -1);
        UT_ASSERT_EQ_U64(m.writes, 0);
    }
    setup(&m, &s); m.regs[0x6f] = 0xff;
    UT_ASSERT_EQ_INT(rtk_probe(&s, &mode), -1);
    UT_ASSERT_STR_CONTAINS(s.error, "invalid or unstable");

    setup(&m, &s); m.osc_non_isp = true; m.resets = 1;
    UT_ASSERT_EQ_INT(rtk_probe(&s, &mode), -1);
    UT_ASSERT_STR_CONTAINS(s.error, "invalid or unstable");
}

UTEST(enter, rejects_probe_failure_ff_already_isp_reuse_and_pre_cancel) {
    Mock m; RtkSession s;
    setup(&m, &s); m.probe_error = true;
    UT_ASSERT_EQ_INT(rtk_enter(&s), -1);
    UT_ASSERT(!s.entry_attempted);
    UT_ASSERT_EQ_U64(m.writes, 0);
    UT_ASSERT_EQ_INT(rtk_finish(&s), 0);
    UT_ASSERT_EQ_U64(m.writes, 0);

    setup(&m, &s); m.regs[0x6f] = 0xff;
    UT_ASSERT_EQ_INT(rtk_enter(&s), -1);
    UT_ASSERT_EQ_U64(m.writes, 0);

    setup(&m, &s); m.regs[0x6f] = 0x81;
    UT_ASSERT_EQ_INT(rtk_enter(&s), -1);
    UT_ASSERT_STR_CONTAINS(s.error, "already in ISP");
    UT_ASSERT_EQ_U64(m.writes, 0);

    setup(&m, &s); m.cancel = true;
    UT_ASSERT_EQ_INT(rtk_enter(&s), -1);
    UT_ASSERT(!s.entry_attempted);
    UT_ASSERT_EQ_U64(m.writes, 0);

    /* Session cannot be entered twice. */
    setup(&m, &s);
    UT_ASSERT_EQ_INT(rtk_enter(&s), 0);
    UT_ASSERT_EQ_HEX(s.entered_mode, 0x81);
    UT_ASSERT_EQ_INT(rtk_enter(&s), -1);
    UT_ASSERT_STR_CONTAINS(s.error, "already used");
    UT_ASSERT_EQ_INT(rtk_finish(&s), 0);
}

UTEST(enter, uncertain_entry_write_and_wait_failures_trigger_cleanup) {
    Mock m; RtkSession s;
    setup(&m, &s); m.entry_error = true;
    UT_ASSERT_EQ_INT(rtk_enter(&s), -1);
    UT_ASSERT(s.entry_attempted);
    char original[256];
    memcpy(original, s.error, sizeof(original));
    UT_ASSERT_EQ_INT(rtk_finish(&s), 0);
    UT_ASSERT_EQ_U64(m.resets, 1);
    UT_ASSERT_STR_EQ(s.error, original);

    setup(&m, &s); m.never_enter = true;
    UT_ASSERT_EQ_INT(rtk_enter(&s), -1);
    UT_ASSERT(m.time >= 1500);
    UT_ASSERT(!s.entered);
    UT_ASSERT_EQ_INT(rtk_finish(&s), 0);

    setup(&m, &s); m.wait_ff_on_enter = true;
    UT_ASSERT_EQ_INT(rtk_enter(&s), -1);
    UT_ASSERT_STR_CONTAINS(s.error, "returned FF");
    m.wait_ff_on_enter = false;
    UT_ASSERT_EQ_INT(rtk_finish(&s), 0);
}

/* --- Capacity & Identify tests --- */

UTEST(identify, capacity_decoding_covers_all_families_and_bounds) {
    const char *fam = NULL;
    const uint8_t wb[] = {0xef, 0x40, 0x15};
    UT_ASSERT_EQ_U64(rtk_capacity(wb, &fam), 0x200000u);
    UT_ASSERT_STR_CONTAINS(fam, "Winbond");

    const uint8_t mx_min[] = {0xc2, 0x20, 0x13};
    UT_ASSERT_EQ_U64(rtk_capacity(mx_min, &fam), 0x80000u);
    UT_ASSERT_STR_CONTAINS(fam, "Macronix");

    const uint8_t gd_max[] = {0xc8, 0x40, 0x18};
    UT_ASSERT_EQ_U64(rtk_capacity(gd_max, &fam), 0x1000000u);
    UT_ASSERT_STR_CONTAINS(fam, "GigaDevice");

    const uint8_t too_small[] = {0xef, 0x40, 0x12};
    const uint8_t too_big[] = {0xef, 0x40, 0x19};
    const uint8_t unknown_mfr[] = {0x7a, 0x40, 0x15};
    const uint8_t unknown_type[] = {0xc2, 0x25, 0x15};
    UT_ASSERT_EQ_U64(rtk_capacity(too_small, NULL), 0u);
    UT_ASSERT_EQ_U64(rtk_capacity(too_big, NULL), 0u);
    UT_ASSERT_EQ_U64(rtk_capacity(unknown_mfr, &fam), 0u);
    UT_ASSERT_NULL(fam);
    UT_ASSERT_EQ_U64(rtk_capacity(unknown_type, &fam), 0u);
    UT_ASSERT_NULL(fam);
}

UTEST(identify, reads_three_times_and_rejects_bad_or_unstable_ids) {
    Mock m; RtkSession s; RtkFlash f;
    setup(&m, &s);
    UT_ASSERT_EQ_INT(rtk_identify(&s, &f), -1);
    UT_ASSERT_EQ_U64(m.writes, 0);

    setup(&m, &s);
    UT_ASSERT_EQ_INT(rtk_enter(&s), 0);
    UT_ASSERT_EQ_INT(rtk_identify(&s, &f), 0);
    UT_ASSERT_EQ_U64(f.capacity, 0x200000u);
    UT_ASSERT_EQ_U64(m.id_commands, 3);
    UT_ASSERT_EQ_INT(rtk_finish(&s), 0);

    /* Unknown manufacturer still returns 0 with capacity=0 so caller can log ID. */
    setup(&m, &s); m.id[0] = 0x1f; m.id[1] = 0x85; m.id[2] = 0x01;
    UT_ASSERT_EQ_INT(rtk_enter(&s), 0);
    UT_ASSERT_EQ_INT(rtk_identify(&s, &f), 0);
    UT_ASSERT_EQ_U64(f.capacity, 0u);
    UT_ASSERT_NULL(f.family);
    UT_ASSERT_EQ_INT(rtk_finish(&s), 0);

    /* Invalid IDs: 00, FF, 7F, all-equal. */
    const uint8_t bad_ids[][3] = {{0x00, 0x20, 0x15}, {0xff, 0x20, 0x15},
                                  {0x7f, 0x20, 0x15}, {0xaa, 0xaa, 0xaa}};
    for (size_t i = 0; i < sizeof(bad_ids) / sizeof(bad_ids[0]); ++i) {
        setup(&m, &s); memcpy(m.id, bad_ids[i], 3);
        UT_ASSERT_EQ_INT(rtk_enter(&s), 0);
        UT_ASSERT_EQ_INT(rtk_identify(&s, &f), -1);
        UT_ASSERT_STR_CONTAINS(s.error, "Invalid JEDEC ID");
        UT_ASSERT_EQ_INT(rtk_finish(&s), 0);
    }

    /* Unstable ID between reads. */
    setup(&m, &s); m.id_unstable = true;
    UT_ASSERT_EQ_INT(rtk_enter(&s), 0);
    UT_ASSERT_EQ_INT(rtk_identify(&s, &f), -1);
    UT_ASSERT_STR_CONTAINS(s.error, "changed between reads");
    UT_ASSERT_EQ_INT(rtk_finish(&s), 0);

    /* SPI busy timeout and FF during wait. */
    setup(&m, &s); m.id_busy = true;
    UT_ASSERT_EQ_INT(rtk_enter(&s), 0);
    UT_ASSERT_EQ_INT(rtk_identify(&s, &f), -1);
    UT_ASSERT(m.time >= 1500);
    UT_ASSERT_EQ_INT(rtk_finish(&s), 0);

    setup(&m, &s); m.wait_ff_on_id = true;
    UT_ASSERT_EQ_INT(rtk_enter(&s), 0);
    UT_ASSERT_EQ_INT(rtk_identify(&s, &f), -1);
    UT_ASSERT_STR_CONTAINS(s.error, "returned FF");
    UT_ASSERT_EQ_INT(rtk_finish(&s), 0);

    /* Transport write/read errors during read_id_once. */
    setup(&m, &s);
    UT_ASSERT_EQ_INT(rtk_enter(&s), 0);
    m.fail_write_on_reg = true; m.fail_write_reg = 0x61;
    UT_ASSERT_EQ_INT(rtk_identify(&s, &f), -1);
    m.fail_write_on_reg = false;
    UT_ASSERT_EQ_INT(rtk_finish(&s), 0);

    setup(&m, &s);
    UT_ASSERT_EQ_INT(rtk_enter(&s), 0);
    m.fail_read_at = m.reads + 2; /* fails reading 0x67 */
    UT_ASSERT_EQ_INT(rtk_identify(&s, &f), -1);
    m.fail_read_at = 0;
    UT_ASSERT_EQ_INT(rtk_finish(&s), 0);
}

/* --- Flash Read tests --- */

UTEST(read, exact_bytes_across_boundaries_and_chunk_sizes) {
    const uint32_t offsets[] = {0, 1, 4095, 65535, 0x1ff001, 0xffffff};
    const uint32_t lengths[] = {7001, 7001, 7001, 7001, 7001, 1};
    const size_t chunks[] = {1, 16, 128, 256};
    for (size_t i = 0; i < sizeof(offsets) / sizeof(offsets[0]); ++i) {
        for (size_t j = 0; j < sizeof(chunks) / sizeof(chunks[0]); ++j) {
            Mock m; RtkSession s;
            setup(&m, &s);
            UT_ASSERT_EQ_INT(rtk_enter(&s), 0);
            Sink out = {.start = offsets[i]};
            UT_ASSERT_EQ_INT(rtk_read_region(&s, out.start, lengths[i], chunks[j], verify_sink, &out), 0);
            UT_ASSERT_EQ_U64(out.count, lengths[i]);
            UT_ASSERT_EQ_HEX(m.regs[0x6c], 0x25);
            UT_ASSERT_EQ_INT(rtk_finish(&s), 0);
        }
    }
}

UTEST(read, full_two_pass_2mib_read) {
    Mock m; RtkSession s;
    setup(&m, &s);
    UT_ASSERT_EQ_INT(rtk_enter(&s), 0);
    Sink full = {0};
    UT_ASSERT_EQ_INT(rtk_read_region(&s, 0, 0x200000, 128, verify_sink, &full), 0);
    UT_ASSERT_EQ_U64(full.count, 0x200000u);
    full.count = 0;
    UT_ASSERT_EQ_INT(rtk_read_region(&s, 0, 0x200000, 128, verify_sink, &full), 0);
    UT_ASSERT_EQ_U64(full.count, 0x200000u);
    UT_ASSERT_EQ_INT(rtk_finish(&s), 0);
}

UTEST(read, rejects_invalid_args_6c_ff_transport_and_sink_errors) {
    Mock m; RtkSession s; Sink out = {0};
    setup(&m, &s);
    UT_ASSERT_EQ_INT(rtk_read_region(&s, 0, 16, 16, verify_sink, &out), -1);
    UT_ASSERT_EQ_U64(m.writes, 0);

    setup(&m, &s); UT_ASSERT_EQ_INT(rtk_enter(&s), 0);
    unsigned w = m.writes;
    UT_ASSERT_EQ_INT(rtk_read_region(&s, 0, 100, 0, verify_sink, &out), -1);
    UT_ASSERT_EQ_INT(rtk_read_region(&s, 0, 100, RTK_MAX_CHUNK + 1, verify_sink, &out), -1);
    UT_ASSERT_EQ_INT(rtk_read_region(&s, 0, 100, 16, NULL, &out), -1);
    UT_ASSERT_EQ_INT(rtk_read_region(&s, 0, 0, 16, verify_sink, &out), -1);
    UT_ASSERT_EQ_INT(rtk_read_region(&s, RTK_MAX_CAPACITY, 1, 16, verify_sink, &out), -1);
    UT_ASSERT_EQ_INT(rtk_read_region(&s, 0xffffff, 2, 16, verify_sink, &out), -1);
    UT_ASSERT_EQ_U64(m.writes, w);

    /* 6C == FF must fail before modifying 6C. */
    m.regs[0x6c] = 0xff;
    UT_ASSERT_EQ_INT(rtk_read_region(&s, 0, 16, 16, verify_sink, &out), -1);
    UT_ASSERT_STR_CONTAINS(s.error, "6C returned FF");
    UT_ASSERT_EQ_U64(m.writes, w);
    m.regs[0x6c] = 0xe5;

    /* Failing 0x6c read. */
    m.fail_read_at = m.reads + 1;
    UT_ASSERT_EQ_INT(rtk_read_region(&s, 0, 16, 16, verify_sink, &out), -1);
    m.fail_read_at = 0;

    /* Failing control write (0x64) and dummy read (0x70). */
    m.fail_write_on_reg = true; m.fail_write_reg = 0x64;
    UT_ASSERT_EQ_INT(rtk_read_region(&s, 0, 16, 16, verify_sink, &out), -1);
    m.fail_write_on_reg = false;

    m.fail_read_at = m.reads + 2; /* 1: 0x6c, 2: dummy 0x70 */
    UT_ASSERT_EQ_INT(rtk_read_region(&s, 0, 16, 16, verify_sink, &out), -1);
    m.fail_read_at = 0;

    /* Failing sink. */
    UT_ASSERT_EQ_INT(rtk_read_region(&s, 0, 100, 16, failing_sink, NULL), -1);
    UT_ASSERT_STR_CONTAINS(s.error, "Dump consumer failed");
    UT_ASSERT_EQ_INT(rtk_finish(&s), 0);

    /* FIFO error aborts without retry. */
    setup(&m, &s); UT_ASSERT_EQ_INT(rtk_enter(&s), 0);
    m.fifo_error = true; out = (Sink){0};
    UT_ASSERT_EQ_INT(rtk_read_region(&s, 0, 8192, 16, verify_sink, &out), -1);
    UT_ASSERT_EQ_U64(m.fifo_reads, 4);
    UT_ASSERT_EQ_U64(out.count, 32);
    UT_ASSERT_EQ_INT(rtk_finish(&s), 0);

    /* Cancellation mid-read stops reading and does not suppress reset. */
    setup(&m, &s); UT_ASSERT_EQ_INT(rtk_enter(&s), 0);
    m.cancel_at = 20; out = (Sink){0};
    UT_ASSERT_EQ_INT(rtk_read_region(&s, 0, 8192, 16, verify_sink, &out), -1);
    UT_ASSERT(m.cancel && out.count < 8192);
    UT_ASSERT_EQ_INT(rtk_finish(&s), 0);
    UT_ASSERT_EQ_U64(m.resets, 1);
}

/* --- Reset, Finish & Recover tests --- */

UTEST(reset, preserves_ee_bits_and_handles_ee_read_errors_and_idempotency) {
    Mock m; RtkSession s;
    setup(&m, &s); UT_ASSERT_EQ_INT(rtk_enter(&s), 0);
    UT_ASSERT_EQ_INT(rtk_finish(&s), 0);
    UT_ASSERT(s.reset_confirmed);
    UT_ASSERT_EQ_HEX(m.last_ee_written, 0x16); /* 0x14 | 0x02 */
    UT_ASSERT_EQ_U64(m.resets, 1);
    UT_ASSERT_EQ_INT(rtk_finish(&s), 0);
    UT_ASSERT_EQ_U64(m.resets, 1);

    setup(&m, &s); m.ee_read_error = true;
    UT_ASSERT_EQ_INT(rtk_enter(&s), 0);
    UT_ASSERT_EQ_INT(rtk_finish(&s), 0);
    UT_ASSERT_EQ_HEX(m.last_ee_written, 0x02);

    setup(&m, &s); m.ee_read_ff = true;
    UT_ASSERT_EQ_INT(rtk_enter(&s), 0);
    UT_ASSERT_EQ_INT(rtk_finish(&s), 0);
    UT_ASSERT_EQ_HEX(m.last_ee_written, 0x02);
}

UTEST(reset, nack_on_success_glitch_rejection_oscillation_and_retry_once) {
    Mock m; RtkSession s;
    /* NACK on successful reset: readback confirms without re-sending EE. */
    setup(&m, &s); UT_ASSERT_EQ_INT(rtk_enter(&s), 0); m.reset_error = true;
    UT_ASSERT_EQ_INT(rtk_finish(&s), 0);
    UT_ASSERT(s.reset_confirmed);
    UT_ASSERT_EQ_U64(m.resets, 1);

    /* Stuck reset reports cleanup_error. */
    setup(&m, &s); UT_ASSERT_EQ_INT(rtk_enter(&s), 0); m.reset_stuck = true;
    UT_ASSERT_EQ_INT(rtk_finish(&s), -1);
    UT_ASSERT(!s.reset_confirmed);
    UT_ASSERT_STR_CONTAINS(s.cleanup_error, "was sent");

    /* Two transient non-ISP glitch reads followed by ISP must NOT confirm. */
    setup(&m, &s); UT_ASSERT_EQ_INT(rtk_enter(&s), 0);
    m.reset_stuck = true; m.reset_glitch_reads = 2;
    UT_ASSERT_EQ_INT(rtk_finish(&s), -1);
    UT_ASSERT(!s.reset_confirmed);

    /* Oscillating non-ISP mode bytes must time out cleanly instead of hanging. */
    setup(&m, &s); UT_ASSERT_EQ_INT(rtk_enter(&s), 0);
    m.osc_non_isp = true;
    UT_ASSERT_EQ_INT(rtk_finish(&s), -1);
    UT_ASSERT(!s.reset_confirmed);
    UT_ASSERT(m.time >= 10000);

    /* First EE failed on stale handle and device remained in ISP -> retry once (including EE read error). */
    setup(&m, &s); UT_ASSERT_EQ_INT(rtk_enter(&s), 0);
    m.reset_first_fails_and_stays_isp = true;
    m.ee_read_error = true;
    UT_ASSERT_EQ_INT(rtk_finish(&s), 0);
    UT_ASSERT(s.reset_confirmed);
    UT_ASSERT_EQ_U64(m.resets, 2);
    UT_ASSERT_EQ_HEX(m.last_ee_written, 0x02);

    /* Transient 6F read error during reset polling resets stable counter. */
    setup(&m, &s); UT_ASSERT_EQ_INT(rtk_enter(&s), 0);
    m.probe_error = true;
    UT_ASSERT_EQ_INT(rtk_finish(&s), -1);
    UT_ASSERT(!s.reset_confirmed);

    /* Both first and retry EE writes fail -> reports "could not be confirmed". */
    setup(&m, &s); UT_ASSERT_EQ_INT(rtk_enter(&s), 0);
    m.reset_error = true; m.reset_stuck = true;
    UT_ASSERT_EQ_INT(rtk_finish(&s), -1);
    UT_ASSERT_STR_CONTAINS(s.cleanup_error, "could not be confirmed");
    UT_ASSERT_EQ_U64(m.resets, 2);
}

UTEST(recover, explicit_recovery_behaviour_and_no_double_reset) {
    Mock m; RtkSession s;
    /* Probe fails. */
    setup(&m, &s); m.probe_error = true;
    UT_ASSERT_EQ_INT(rtk_recover(&s), -1);
    UT_ASSERT(!s.reset_attempted && !s.entry_attempted && !s.recover_attempted);

    /* Display not in ISP -> no reset sent. */
    setup(&m, &s);
    UT_ASSERT_EQ_INT(rtk_recover(&s), -1);
    UT_ASSERT_EQ_U64(m.resets, 0);
    UT_ASSERT(!s.reset_attempted && !s.entry_attempted && !s.recover_attempted);

    /* Pre-existing ISP -> resets once, never fakes entry_attempted. */
    setup(&m, &s); m.regs[0x6f] = 0x81;
    UT_ASSERT_EQ_INT(rtk_recover(&s), 0);
    UT_ASSERT_EQ_U64(m.resets, 1);
    UT_ASSERT_EQ_U64(m.entries, 0);
    UT_ASSERT(!s.entry_attempted && s.recover_attempted && s.reset_confirmed);
    unsigned reads_after_recovery = m.reads;
    UT_ASSERT_EQ_INT(rtk_enter(&s), -1);
    UT_ASSERT_EQ_INT(rtk_recover(&s), -1);
    UT_ASSERT_STR_CONTAINS(s.error, "already used");
    UT_ASSERT_EQ_U64(m.reads, reads_after_recovery);
    UT_ASSERT_EQ_U64(m.entries, 0);
    UT_ASSERT(!(m.regs[0x6f] & 0x80));
    UT_ASSERT_EQ_INT(rtk_finish(&s), 0);
    UT_ASSERT_EQ_U64(m.resets, 1);

    /* Entered session cannot call rtk_recover(). */
    setup(&m, &s); UT_ASSERT_EQ_INT(rtk_enter(&s), 0);
    UT_ASSERT_EQ_INT(rtk_recover(&s), -1);
    UT_ASSERT_STR_CONTAINS(s.error, "already used");
    UT_ASSERT_EQ_INT(rtk_finish(&s), 0);

    /* Stuck recover followed by rtk_finish must NOT double-reset. */
    setup(&m, &s); m.regs[0x6f] = 0x81; m.reset_stuck = true;
    UT_ASSERT_EQ_INT(rtk_recover(&s), -1);
    UT_ASSERT_EQ_U64(m.resets, 1);
    UT_ASSERT(s.reset_attempted && !s.reset_confirmed && !s.entry_attempted);
    reads_after_recovery = m.reads;
    UT_ASSERT_EQ_INT(rtk_enter(&s), -1);
    UT_ASSERT_EQ_U64(m.reads, reads_after_recovery);
    UT_ASSERT_EQ_INT(rtk_finish(&s), 0);
    UT_ASSERT_EQ_U64(m.resets, 1);
}

UTEST(api, rejects_null_outputs) {
    Mock m; RtkSession s;
    setup(&m, &s);
    UT_ASSERT_EQ_INT(rtk_probe(&s, NULL), -1);
    UT_ASSERT_EQ_U64(m.reads, 0);
    UT_ASSERT_EQ_INT(rtk_enter(&s), 0);
    UT_ASSERT_EQ_INT(rtk_identify(&s, NULL), -1);
    /* rtk_sfdp_read clears *out on early failure, and rtk_read_sfdp clears stale s.error. */
    RtkSfdpInfo sf;
    memset(&sf, 0xaa, sizeof(sf));
    m.fail_read_at = m.reads + 1;
    snprintf(s.error, sizeof(s.error), "stale");
    UT_ASSERT_EQ_INT(rtk_read_sfdp(&s, &sf), -1);
    UT_ASSERT(!sf.supported && sf.table_count == 0 && sf.raw_bfpt_len == 0);
    UT_ASSERT_STR_CONTAINS(s.error, "I2C read failed");
    m.fail_read_at = 0;
    /* Invalid SFDP parameter header (overflowing offset) sets s.error cleanly without stale error. */
    snprintf(s.error, sizeof(s.error), "stale");
    UT_ASSERT_EQ_INT(rtk_read_sfdp(&s, &sf), -1);
    UT_ASSERT_STR_CONTAINS(s.error, "Invalid or unreadable SFDP");
    UT_ASSERT_EQ_INT(rtk_finish(&s), 0);
}

UTEST(backup, verification_modes_select_independent_or_fast_reads) {
    for (size_t primary = 1; primary <= 256; ++primary)
        UT_ASSERT_EQ_U64(backup_reference_chunk(primary), primary == 1 ? 2 : 1);
    const size_t fast[][2] = {{1, 2}, {2, 1}, {3, 1}, {4, 3}, {32, 31}, {64, 48}, {128, 64}, {256, 64}};
    for (size_t i = 0; i < sizeof(fast) / sizeof(fast[0]); ++i)
        UT_ASSERT_EQ_U64(fast_dump_reference_chunk(fast[i][0]), fast[i][1]);
}

UTEST_MAIN()
