#include "utest.h"
#include "g32x_sfdp_fixture.h"
#include "../src/rtk_flash.c"
#include <stdlib.h>

/* Realistic offline SPI NOR flash simulator:
 * - Programming only clears 1 -> 0 bits (mem[a] &= byte)
 * - Sector erase uses the physical unit configured on the mock
 * - Enforces BP/SRWD write protection, WP gate (0x223B), and Winbond WPS=1 sector locks
 * - Detects 256-byte page boundary crossing (wraps like real NOR flash)
 * - Rejects Chip Erase opcodes (0xC7, 0x60) unconditionally
 */
typedef struct {
    uint8_t regs[256];
    uint8_t id[3];
    uint8_t sr1, sr2, sr3, scur;
    uint8_t nv_sr1, nv_sr2;
    bool has_sfdp;
    uint8_t sfdp[256];
    uint8_t wp_gate;
    uint8_t idx_hi, idx_lo;
    bool idx_bank_mode;
    uint8_t *mem;
    bool *sector_locked; /* for Winbond WPS=1 */
    uint32_t capacity, erase_size;
    bool fail_next_unlocked_status, ignore_relock, lose_erase_ack, corrupt_sr2_lock;
    uint32_t corrupt_read_offset;
    uint32_t stuck_erase_address, disconnect_at;
    bool disconnected, replace_chip_on_stuck_read, busy_on_stuck_read;
    unsigned sr3_reads, sector_unlocks, sector_locks;
    unsigned status_write_ms, erase_ms_after_lost_ack;
    uint64_t flash_busy_until;
    unsigned erase_ms, program_ms;
    unsigned mode_reads_until_loss;
    uint8_t mode_after_loss;
    uint64_t erase_busy_until, program_busy_until, fifo_ready_at;
    bool cancel_while_flash_busy;
    uint8_t fifo[RTK_FLASH_PAGE_SIZE];
    size_t fifo_len;
    uint32_t read_cursor;
    bool dummy;
    uint64_t time;
    unsigned reads, writes, erases, programs, resets, wrdi_count, global_locks;
    bool cancel, force_wp_stuck, force_verify_corrupt, reset_stuck;
    bool reset_first_fails_and_stays_isp;
    unsigned cancel_after_erases;
} NorMock;

static void nor_init(NorMock *m, uint32_t cap, const uint8_t id[3],
                     uint8_t sr1, uint8_t sr2, uint8_t sr3) {
    memset(m, 0, sizeof(*m));
    m->capacity = cap;
    m->erase_size = RTK_FLASH_SECTOR_SIZE;
    m->corrupt_read_offset = 0x1005;
    m->stuck_erase_address = m->disconnect_at = UINT32_MAX;
    memcpy(m->id, id, 3);
    m->sr1 = m->nv_sr1 = sr1;
    m->sr2 = m->nv_sr2 = sr2;
    m->sr3 = sr3;
    memset(m->sfdp, 0xff, sizeof(m->sfdp));
    m->regs[0x6f] = 0x00;
    m->regs[0x6c] = 0x45;
    m->regs[0xee] = 0x04;
    m->mem = malloc(cap);
    m->sector_locked = calloc(cap / RTK_FLASH_SECTOR_SIZE, sizeof(bool));
    for (uint32_t i = 0; i < cap; ++i)
        m->mem[i] = (uint8_t)((i * 19u) ^ (i >> 8) ^ (i >> 16) ^ 0x55u);
    if (sr3 & 0x04) {
        for (uint32_t s = 0; s < cap / RTK_FLASH_SECTOR_SIZE; ++s)
            m->sector_locked[s] = true;
    }
}

static void nor_free(NorMock *m) {
    free(m->mem); m->mem = NULL;
    free(m->sector_locked); m->sector_locked = NULL;
}

static uint32_t nor_lock_index(const NorMock *m, uint32_t addr) {
    if (addr >= 65536 && addr < m->capacity - 65536) addr &= ~UINT32_C(65535);
    return addr / RTK_FLASH_SECTOR_SIZE;
}

static bool nor_sector_is_protected(const NorMock *m, uint32_t addr) {
    if (m->id[0] == 0xef && (m->sr3 & 0x04))
        return m->sector_locked[nor_lock_index(m, addr)];
    if (m->id[0] == 0xc2) return (m->sr1 & 0x3c) != 0;
    return (m->sr1 & 0x7c) != 0 || (m->sr2 & 0x40) != 0;
}

static uint32_t nor_address(const NorMock *m) {
    return ((uint32_t)m->regs[0x64] << 16) | ((uint32_t)m->regs[0x65] << 8) | m->regs[0x66];
}

static int nor_read(void *ctx, uint8_t reg, uint8_t *out, size_t len) {
    NorMock *m = ctx;
    ++m->reads; ++m->time;
    if (m->disconnected) return -1;
    if (m->fail_next_unlocked_status && reg == 0x67 && m->regs[0x61] == 0x05 && m->sr1 == 0) {
        m->fail_next_unlocked_status = false; return -1;
    }
    if (reg == 0x60 && m->time < m->erase_busy_until) {
        out[0] = m->regs[reg] | 0x01u;
        return 0;
    }
    if (reg == 0x6f) {
        if (m->mode_reads_until_loss && --m->mode_reads_until_loss == 0)
            m->regs[reg] = m->mode_after_loss;
        out[0] = m->regs[reg];
        if (m->time < m->fifo_ready_at) out[0] &= (uint8_t)~0x10u;
        if (m->time < m->program_busy_until) out[0] |= 0x20u;
        return 0;
    }
    if (reg == 0x70) {
        if (m->time < m->erase_busy_until || m->time < m->program_busy_until) return -1;
        for (size_t i = 0; i < len; ++i) {
            if (m->dummy) { out[i] = 0xee; m->dummy = false; }
            else {
                uint32_t idx = m->read_cursor % m->capacity;
                if (idx == m->disconnect_at) { m->disconnected = true; return -1; }
                if (idx == m->stuck_erase_address && m->replace_chip_on_stuck_read) m->id[0] = 0xc2;
                if (idx == m->stuck_erase_address && m->busy_on_stuck_read) m->flash_busy_until = UINT64_MAX;
                uint8_t v = m->mem[idx];
                if (m->force_verify_corrupt && m->programs > 0 && idx == m->corrupt_read_offset) v ^= 0x01;
                out[i] = v;
            }
            m->read_cursor = (m->read_cursor + 1u) & 0xffffffu;
        }
        return 0;
    }
    if (reg >= 0x67 && reg <= 0x69) { out[0] = m->regs[reg]; return 0; }
    out[0] = m->regs[reg];
    return 0;
}

static int nor_write(void *ctx, uint8_t reg, uint8_t val) {
    NorMock *m = ctx;
    ++m->writes; ++m->time;
    if (m->disconnected) return -1;
    switch (reg) {
        case 0xf4:
            if (val == 0x9f) m->idx_bank_mode = true;
            else { m->idx_bank_mode = false; m->idx_lo = val; }
            return 0;
        case 0xf5:
            if (m->idx_bank_mode) m->idx_hi = val;
            else if (m->idx_hi == 0x22 && m->idx_lo == 0x3b) m->wp_gate = val;
            return 0;
        case 0x6f:
            if (val == 0x81) {
                m->regs[0x6f] = 0x92; /* ISP=1, FIFO empty bit 0x10=1, write busy 0x20=0 */
                return 0;
            }
            if ((val & 0xa0) == 0xa0) {
                /* Execute Page Program from FIFO! */
                uint32_t addr = nor_address(m);
                size_t n = (size_t)m->regs[0x71] + 1u;
                if (m->time < m->erase_busy_until || m->time < m->program_busy_until) return -1;
                if (n != m->fifo_len || m->regs[0x6d] != 0x02) return -1;
                if (!nor_sector_is_protected(m, addr & ~(RTK_FLASH_SECTOR_SIZE - 1u))) {
                    uint32_t page_base = addr & ~0xffu;
                    uint32_t col = addr & 0xffu;
                    for (size_t i = 0; i < n; ++i) {
                        uint32_t dst = page_base | ((col + (uint32_t)i) & 0xffu);
                        m->mem[dst % m->capacity] &= m->fifo[i];
                    }
                }
                ++m->programs;
                m->program_busy_until = m->time + m->program_ms;
                m->fifo_len = 0;
                m->regs[0x6f] = (uint8_t)((val & ~0x20u) | 0x10u);
                return 0;
            }
            return -1;
        case 0xee:
            if (!(val & 0x02)) return -1;
            ++m->resets;
            if (m->reset_first_fails_and_stays_isp && m->resets == 1) return -1;
            if (!m->reset_stuck) m->regs[0x6f] = 0x00;
            return 0;
        case 0x60:
            m->regs[0x60] = val;
            if (val & 0x01) {
                uint8_t op = m->regs[0x61];
                if (op == 0xc7 || op == 0x60) abort(); /* Chip Erase MUST NEVER happen */
                if (m->time < m->flash_busy_until && op != 0x05) {
                    /* The ISP transfer completes even when the NOR ignores the opcode. */
                    memset(&m->regs[0x67], 0xff, 3);
                    m->regs[0x60] = (uint8_t)(val & ~1u);
                    return 0;
                }
                if (op == 0x9f) {
                    memcpy(&m->regs[0x67], m->id, 3);
                } else if (op == 0x90) {
                    if (val != 0x5f) return -1;
                    uint8_t dev = (uint8_t)(m->id[2] - 1u);
                    m->regs[0x67] = m->id[0];
                    m->regs[0x68] = dev;
                    m->regs[0x69] = m->id[0];
                } else if (op == 0xab) {
                    if (val != 0x5f) return -1;
                    uint8_t es = (uint8_t)(m->id[2] - 1u);
                    m->regs[0x67] = es;
                    m->regs[0x68] = es;
                    m->regs[0x69] = es;
                } else if (op == 0x2b) {
                    if (val != 0x43) return -1;
                    m->regs[0x67] = m->scur;
                } else if (op == 0x5a) {
                    if (val != 0x5f) return -1;
                    uint32_t a = ((uint32_t)m->regs[0x64] << 16) |
                                 ((uint32_t)m->regs[0x65] << 8) | m->regs[0x66];
                    m->regs[0x67] = 0xff; /* dummy byte */
                    m->regs[0x68] = (m->has_sfdp && a < sizeof(m->sfdp)) ? m->sfdp[a] : 0xff;
                    m->regs[0x69] = (m->has_sfdp && a + 1u < sizeof(m->sfdp)) ? m->sfdp[a + 1u] : 0xff;
                } else if (op == 0x05) {
                    m->regs[0x67] = (uint8_t)(m->sr1 | (m->time < m->flash_busy_until));
                } else if (op == 0x35) {
                    m->regs[0x67] = m->sr2;
                } else if (op == 0x15) {
                    ++m->sr3_reads;
                    m->regs[0x67] = m->sr3;
                } else if (op == 0x01) {
                    if (m->wp_gate == 1 && !m->force_wp_stuck) {
                        uint8_t mode = (uint8_t)(val & 0xfe);
                        bool use_ewsr = (mode == 0x88 || mode == 0x90);
                        bool two_byte = (mode == 0x70 || mode == 0x90);
                        if (m->id[0] == 0xc2 && mode != 0x68) return -1; /* modeled one-SR Macronix parts */
                        if (!use_ewsr && mode != 0x68 && mode != 0x70) return -1;
                        uint8_t enable = use_ewsr ? m->regs[0x63] : m->regs[0x62];
                        if (enable != 0x06 && (enable != 0x50 || m->id[0] == 0xc2))
                            return -1;
                        m->sr1 = m->regs[0x64];
                        if (two_byte) {
                            m->sr2 = m->regs[0x65];
                            if (m->corrupt_sr2_lock) m->sr2 ^= 1;
                        }
                        if (enable == 0x06) {
                            m->nv_sr1 = m->sr1;
                            if (two_byte) m->nv_sr2 = m->sr2;
                            m->flash_busy_until = m->time + m->status_write_ms;
                        }
                    }
                } else if (op == 0x04) {
                    ++m->wrdi_count;
                } else if (op == 0x7e) {
                    ++m->global_locks;
                    for (uint32_t s = 0; s < m->capacity / RTK_FLASH_SECTOR_SIZE; ++s)
                        m->sector_locked[s] = true;
                } else if (op == 0x39 || op == 0x36 || op == 0x3d) {
                    uint32_t a = ((uint32_t)m->regs[0x64] << 16) |
                                 ((uint32_t)m->regs[0x65] << 8) | m->regs[0x66];
                    if (a >= m->capacity || !(m->sr3 & 4)) return -1;
                    bool *locked = &m->sector_locked[nor_lock_index(m, a)];
                    if (op == 0x3d) {
                        if (val != 0x5b) return -1;
                        m->regs[0x67] = *locked;
                    } else {
                        if (val != 0x79) return -1;
                        if (op == 0x39) { ++m->sector_unlocks; *locked = false; }
                        else { ++m->sector_locks; if (!m->ignore_relock) *locked = true; }
                    }
                } else if (op == 0x20) {
                    if (val != 0xb9 || m->time < m->erase_busy_until || m->time < m->program_busy_until) return -1;
                    uint32_t a = nor_address(m);
                    a &= ~(m->erase_size - 1u);
                    if (!nor_sector_is_protected(m, a)) {
                        memset(m->mem + a, 0xff, m->erase_size);
                        if (a == m->stuck_erase_address) m->mem[a] = 0;
                    }
                    ++m->erases;
                    m->erase_busy_until = m->time + m->erase_ms;
                    if (m->lose_erase_ack) {
                        m->lose_erase_ack = false;
                        m->flash_busy_until = m->time + m->erase_ms_after_lost_ack;
                        m->regs[0x60] = (uint8_t)(val & ~1u);
                        return -1;
                    }
                    if (m->cancel_after_erases && m->erases >= m->cancel_after_erases)
                        m->cancel = true;
                }
                m->regs[0x60] = (uint8_t)(val & ~0x01u);
            }
            return 0;
        case 0x64: case 0x65: case 0x66:
            m->regs[reg] = val;
            if (reg == 0x66) {
                m->read_cursor = ((uint32_t)m->regs[0x64] << 16) |
                                 ((uint32_t)m->regs[0x65] << 8) | m->regs[0x66];
                m->dummy = true;
            }
            return 0;
        case 0x61: case 0x62: case 0x63: case 0x6a: case 0x6b: case 0x6c: case 0x6d: case 0x71:
            m->regs[reg] = val;
            return 0;
        default:
            return -1;
    }
}

static int nor_write_bytes(void *ctx, uint8_t reg, const uint8_t *data, size_t len) {
    NorMock *m = ctx;
    ++m->writes; ++m->time;
    if (m->disconnected) return -1;
    if (reg != 0x70 || len == 0 || len > RTK_FLASH_PAGE_SIZE ||
        m->time < m->fifo_ready_at || len != (size_t)m->regs[0x71] + 1u) return -1;
    memcpy(m->fifo, data, len);
    m->fifo_len = len;
    return 0;
}

static uint64_t nor_now(void *ctx) { return ((NorMock *)ctx)->time; }
static void nor_sleep(void *ctx, unsigned ms) {
    NorMock *m = ctx;
    if (m->cancel_while_flash_busy && m->time < m->flash_busy_until) m->cancel = true;
    m->time += ms;
}
static bool nor_cancel(void *ctx) { return ((NorMock *)ctx)->cancel; }

static RtkFlashIO nor_io(NorMock *m) {
    return (RtkFlashIO){m, nor_read, nor_write, nor_write_bytes, nor_now, nor_sleep, nor_cancel};
}

/* --- Tests --- */

static int open_reference_macronix(NorMock *m, RtkFlashSession *s) {
    const uint8_t id[] = {0xc2, 0x20, 0x15};
    nor_init(m, 0x200000, id, 0x90, 0x5a, 0);
    m->has_sfdp = true;
    load_g32x_sfdp(m->sfdp);
    m->status_write_ms = 40;
    rtk_flash_init(s, nor_io(m));
    RtkFlashProbeInfo probe;
    if (rtk_flash_enter(s) || rtk_flash_identify(s, NULL) || rtk_flash_read_probe_info(s, &probe) ||
        rtk_flash_resolve_profile(s, &probe, NULL)) return -1;
    rtk_flash_allow_writes(s, true);
    return rtk_flash_unprotect(s);
}

/* Check what is on the bus when the FIFO is loaded, independently of when the
 * simulated NOR consumes the address. The middle erased page has no transfer. */
static int check_reference_page_transfer(void *ctx, uint8_t reg, const uint8_t *data, size_t len) {
    static const struct { uint32_t address; size_t length; } transfers[] = {
        {0x0120f0, 16}, {0x012100, 256}, {0x012300, 17}
    };
    NorMock *m = ctx;
    unsigned i = m->programs;
    if (i >= sizeof(transfers) / sizeof(transfers[0]) || nor_address(m) != transfers[i].address ||
        len != transfers[i].length || m->regs[0x71] != len - 1u) return -1;
    /* FIFO ready and program idle are independent. Make the first launch wait. */
    if (!i) m->program_busy_until = m->time + 35;
    return nor_write_bytes(ctx, reg, data, len);
}

UTEST(rcdtool, staged_pages_wait_for_completion_and_restore_one_status_byte) {
    NorMock m;
    RtkFlashSession s;
    UT_ASSERT_EQ_INT(open_reference_macronix(&m, &s), 0);
    UT_ASSERT_EQ_HEX(m.sr1, 0x00);
    UT_ASSERT(!s.chip.has_sr2 && !s.chip.has_sr3);

    uint8_t *expected = malloc(m.capacity);
    UT_ASSERT_NOT_NULL(expected);
    memcpy(expected, m.mem, m.capacity);
    memset(expected + 0x012000, 0xff, 4096);
    m.erase_ms = 80;
    UT_ASSERT_EQ_INT(rtk_flash_erase_sector(&s, 0x012000), 0);
    UT_ASSERT(m.time >= m.erase_busy_until);

    uint8_t data[16 + 256 + 256 + 17];
    for (size_t i = 0; i < sizeof(data); ++i) data[i] = (uint8_t)i;
    memset(data + 16 + 256, 0xff, 256);
    memcpy(expected + 0x0120f0, data, sizeof(data));
    m.fifo_ready_at = m.time + 60;
    m.program_ms = 80;
    s.io.write_bytes = check_reference_page_transfer;
    UT_ASSERT_EQ_INT(rtk_flash_program_page(&s, 0x0120f0, data, sizeof(data), 256), 0);
    UT_ASSERT_EQ_U64(m.programs, 3);
    UT_ASSERT(m.time >= m.program_busy_until);
    UT_ASSERT_EQ_HEX(m.regs[0x6f], 0x92);
    UT_ASSERT_EQ_INT(rtk_flash_verify_image(&s, expected, m.capacity, 128), 0);
    UT_ASSERT_EQ_INT(rtk_flash_finish(&s), 0);
    UT_ASSERT(s.protection_restored && s.reset_confirmed);
    UT_ASSERT_EQ_HEX(m.sr1, 0x90);
    UT_ASSERT_EQ_HEX(m.nv_sr1, 0x90);
    UT_ASSERT_EQ_HEX(m.sr2, 0x5a);
    free(expected);
    nor_free(&m);
}

UTEST(rcdtool, unavailable_fifo_times_out_before_programming) {
    NorMock m;
    RtkFlashSession s;
    UT_ASSERT_EQ_INT(open_reference_macronix(&m, &s), 0);
    m.fifo_ready_at = UINT64_MAX;
    uint8_t data = 0;
    UT_ASSERT_EQ_INT(rtk_flash_program_page(&s, 0, &data, 1, 1), -1);
    UT_ASSERT_STR_CONTAINS(s.error, "register 6F, mask 10");
    UT_ASSERT_EQ_U64(m.programs, 0);
    UT_ASSERT(!s.image_unverified);
    UT_ASSERT_EQ_INT(rtk_flash_finish(&s), 0);
    UT_ASSERT(s.protection_restored && s.reset_confirmed);
    nor_free(&m);
}

UTEST(rcdtool, stuck_page_completion_stops_the_next_page) {
    NorMock m;
    RtkFlashSession s;
    UT_ASSERT_EQ_INT(open_reference_macronix(&m, &s), 0);
    m.program_ms = 60000;
    uint8_t data[257] = {0};
    UT_ASSERT_EQ_INT(rtk_flash_program_page(&s, 0, data, sizeof(data), 256), -1);
    UT_ASSERT_STR_CONTAINS(s.error, "register 6F, mask 20");
    UT_ASSERT_EQ_U64(m.programs, 1);
    UT_ASSERT(s.image_unverified);
    UT_ASSERT_EQ_INT(rtk_flash_finish(&s), -1);
    UT_ASSERT_EQ_U64(m.resets, 0);
    nor_free(&m);
}

UTEST(rcdtool, stuck_erase_completion_stops_before_page_program) {
    NorMock m;
    RtkFlashSession s;
    UT_ASSERT_EQ_INT(open_reference_macronix(&m, &s), 0);
    uint8_t *original = malloc(m.capacity), *target = malloc(m.capacity);
    UT_ASSERT_NOT_NULL(original);
    UT_ASSERT_NOT_NULL(target);
    memcpy(original, m.mem, m.capacity);
    memcpy(target, original, m.capacity);
    target[0x1000] ^= 1;
    m.erase_ms = 60000;
    UT_ASSERT_EQ_INT(rtk_flash_write_diff(&s, original, target, m.capacity, 128, 128, NULL, NULL, NULL), -1);
    UT_ASSERT_STR_CONTAINS(s.error, "register 60, mask 01");
    UT_ASSERT_EQ_U64(m.erases, 1);
    UT_ASSERT_EQ_U64(m.programs, 0);
    UT_ASSERT(s.image_unverified);
    UT_ASSERT_EQ_INT(rtk_flash_finish(&s), -1);
    UT_ASSERT_EQ_U64(m.resets, 0);
    free(original);
    free(target);
    nor_free(&m);
}

UTEST(rcdtool, mode_loss_stops_erase_before_staging_at_launch_and_on_completion) {
    for (unsigned poll = 1; poll <= 3; ++poll) {
        NorMock m;
        RtkFlashSession s;
        UT_ASSERT_EQ_INT(open_reference_macronix(&m, &s), 0);
        const uint32_t address = 0x12000;
        uint8_t before = m.mem[address];
        unsigned writes = m.writes;
        m.mode_reads_until_loss = poll;
        m.mode_after_loss = 0;
        UT_ASSERT_EQ_INT(rtk_flash_erase_sector(&s, address), -1);
        UT_ASSERT_STR_CONTAINS(s.error, "ISP mode lost");
        if (poll == 1) UT_ASSERT_EQ_U64(m.writes, writes);
        UT_ASSERT_EQ_U64(m.erases, poll == 3 ? 1 : 0);
        UT_ASSERT_EQ_HEX(m.mem[address], poll == 3 ? 0xff : before);
        UT_ASSERT_EQ_INT(s.image_unverified, poll == 3);
        UT_ASSERT_EQ_INT(rtk_flash_finish(&s), -1);
        UT_ASSERT(s.protection_pending && !s.reset_attempted && !m.programs);
        nor_free(&m);
    }
}

UTEST(rcdtool, mode_loss_stops_staging_launch_and_completion) {
    static const struct {
        unsigned poll;
        uint8_t mode;
        unsigned writes, fifo_bytes, launches;
    } cases[] = {
        {1, 0x10, 0, 0, 0},   /* idle before setting the opcode */
        {2, 0x00, 5, 0, 0},   /* FIFO still busy */
        {2, 0x10, 5, 0, 0},   /* FIFO appears ready */
        {3, 0x10, 6, 256, 0}, /* page staged, before launch */
        {4, 0x20, 7, 0, 1},   /* launch acknowledged, still busy */
        {4, 0x00, 7, 0, 1},   /* launch acknowledged, appears complete */
    };
    for (size_t i = 0; i < sizeof(cases) / sizeof(cases[0]); ++i) {
        NorMock m;
        RtkFlashSession s;
        UT_ASSERT_EQ_INT(open_reference_macronix(&m, &s), 0);
        m.mode_reads_until_loss = cases[i].poll;
        m.mode_after_loss = cases[i].mode;
        unsigned writes_before = m.writes;
        uint64_t start = m.time;
        uint8_t pages[257] = {1};
        UT_ASSERT_EQ_INT(rtk_flash_program_page(&s, 0x012000, pages, sizeof(pages), 256), -1);
        UT_ASSERT_STR_CONTAINS(s.error, "ISP mode lost");
        UT_ASSERT(m.time - start < 100); /* fail at the first lost sample, even while busy */
        UT_ASSERT_EQ_U64(m.writes - writes_before, cases[i].writes);
        UT_ASSERT_EQ_U64(m.fifo_len, cases[i].fifo_bytes);
        UT_ASSERT_EQ_U64(m.programs, cases[i].launches);
        UT_ASSERT_EQ_INT(s.image_unverified, cases[i].launches != 0);
        UT_ASSERT_EQ_INT(rtk_flash_finish(&s), -1);
        UT_ASSERT_EQ_U64(m.writes - writes_before, cases[i].writes);
        UT_ASSERT(s.protection_pending && !s.reset_attempted);
        nor_free(&m);
    }
}

UTEST(rcdtool, erased_prefix_does_not_arm_or_skip_the_first_nonempty_transfer) {
    NorMock m;
    RtkFlashSession s;
    UT_ASSERT_EQ_INT(open_reference_macronix(&m, &s), 0);
    const uint32_t addr = 0x012000;
    uint8_t pages[2 * RTK_FLASH_PAGE_SIZE];
    memset(pages, 0xff, sizeof(pages));
    memset(m.mem + addr, 0xff, sizeof(pages));
    unsigned writes_before = m.writes;
    UT_ASSERT_EQ_INT(rtk_flash_program_page(&s, addr, pages, sizeof(pages), 256), 0);
    UT_ASSERT_EQ_U64(m.writes, writes_before);
    UT_ASSERT(!s.image_unverified);
    pages[sizeof(pages) - 1] = 0x55;
    UT_ASSERT_EQ_INT(rtk_flash_program_page(&s, addr, pages, sizeof(pages), 256), 0);
    UT_ASSERT_EQ_U64(m.programs, 1);
    UT_ASSERT(memcmp(pages, m.mem + addr, sizeof(pages)) == 0);
    nor_free(&m);
}

UTEST(flash_policy, rejects_chip_erase_and_unenabled_writes) {
    NorMock m; RtkFlashSession s;
    const uint8_t mx[] = {0xc2, 0x20, 0x15};
    nor_init(&m, 0x200000, mx, 0xbc, 0, 0);
    rtk_flash_init(&s, nor_io(&m));

    UT_ASSERT_EQ_INT(rtk_flash_enter(&s), 0);
    UT_ASSERT_EQ_INT(rtk_flash_identify(&s, NULL), 0);
    UT_ASSERT_EQ_INT(rtk_flash_select_profile(&s, rtk_flash_profile("MX25L1605D")), 0);

    /* Writes disabled by default: unlock/erase/program all rejected. */
    UT_ASSERT_EQ_INT(rtk_flash_unprotect(&s), -1);
    UT_ASSERT_EQ_INT(rtk_flash_erase_sector(&s, 0), -1);
    uint8_t dummy[16] = {1};
    UT_ASSERT_EQ_INT(rtk_flash_program_page(&s, 0, dummy, 16, 16), -1);

    /* Even with writes enabled, Chip Erase (0xC7, 0x60) and unused control bytes are rejected. */
    rtk_flash_allow_writes(&s, true);
    UT_ASSERT_EQ_INT(write_checked(&s, 0x61, 0xc7), -1);
    UT_ASSERT_EQ_INT(write_checked(&s, 0x61, 0x60), -1);
    UT_ASSERT_EQ_INT(write_checked(&s, 0x60, 0x60), -1);
    UT_ASSERT_EQ_INT(write_checked(&s, 0x60, 0x61), -1);
    UT_ASSERT_EQ_INT(write_checked(&s, 0x60, 0x90), -1);
    UT_ASSERT_EQ_INT(write_checked(&s, 0x60, 0x91), -1);
    UT_ASSERT_EQ_INT(write_checked(&s, 0x63, 0x50), -1);
    UT_ASSERT_EQ_INT(write_fifo_checked(&s, dummy, 16), -1); /* not unlocked yet */

    UT_ASSERT_EQ_INT(rtk_flash_finish(&s), 0);
    nor_free(&m);
}

UTEST(flash_macronix, full_diff_flash_with_preserve_and_reprotect) {
    NorMock m; RtkFlashSession s;
    const uint8_t mx[] = {0xc2, 0x20, 0x15};
    nor_init(&m, 0x200000, mx, 0xbc, 0, 0);
    rtk_flash_init(&s, nor_io(&m));

    uint8_t *current = malloc(0x200000);
    uint8_t *target = malloc(0x200000);
    memcpy(current, m.mem, 0x200000);
    memcpy(target, m.mem, 0x200000);

    /* Modify 3 sectors: sector 1 (0x1000), sector 2 (all 0xFF except 1 page), and bank 1A (preserved!). */
    memset(target + 0x1000, 0x42, 4096);
    memset(target + 0x2000, 0xff, 4096);
    memset(target + 0x2200, 0x77, 128);
    memset(target + 0x1a0000, 0x99, 4096);

    RtkFlashRange pres = {0x1a0000, 0x10000};
    UT_ASSERT_EQ_INT(rtk_flash_apply_preserves(target, current, 0x200000, &pres, 1), 0);
    UT_ASSERT_EQ_U64(rtk_flash_count_changed_sectors(current, target, 0x200000), 2u);

    UT_ASSERT_EQ_INT(rtk_flash_enter(&s), 0);
    RtkFlashChip chip;
    UT_ASSERT_EQ_INT(rtk_flash_identify(&s, &chip), 0);
    UT_ASSERT_EQ_INT(rtk_flash_select_profile(&s, rtk_flash_profile("MX25L1605D")), 0);
    UT_ASSERT_EQ_INT(chip.kind, RTK_CHIP_MACRONIX);

    rtk_flash_allow_writes(&s, true);
    UT_ASSERT_EQ_INT(rtk_flash_unprotect(&s), 0);
    UT_ASSERT_EQ_HEX(m.sr1, 0x00);
    UT_ASSERT_EQ_HEX(m.wp_gate, 0x00); /* WP gate lowered after WRSR */

    RtkFlashStats stats;
    UT_ASSERT_EQ_INT(rtk_flash_write_diff(&s, current, target, 0x200000, 128, 128, &stats, NULL, NULL), 0);
    UT_ASSERT_EQ_U64(stats.sectors_changed, 2u);
    UT_ASSERT_EQ_U64(stats.sectors_erased, 2u);
    UT_ASSERT_EQ_U64(stats.sectors_verified, 2u);
    UT_ASSERT_EQ_U64(stats.pages_skipped_ff, 15u); /* 15 all-FF pages in sector 0x2000 skipped */
    UT_ASSERT_MEM_EQ(m.mem, target, 0x200000);
    UT_ASSERT_MEM_EQ(m.mem + 0x1a0000, current + 0x1a0000, 0x10000); /* Bank 1A preserved */

    UT_ASSERT_EQ_INT(rtk_flash_finish(&s), 0);
    UT_ASSERT_EQ_HEX(m.sr1, 0xbc); /* Original SR1 restored */
    UT_ASSERT(m.wrdi_count >= 1);
    UT_ASSERT(s.reset_confirmed);
    UT_ASSERT(!s.unlocked);

    free(current); free(target);
    nor_free(&m);
}

UTEST(flash_winbond_and_gd, wps_individual_locks_and_sr2_unlock_protect) {
    /* Winbond WPS=1 must preserve mixed protection across the update. */
    NorMock m; RtkFlashSession s;
    const uint8_t wb[] = {0xef, 0x40, 0x15};
    nor_init(&m, 0x200000, wb, 0xfc, 0x40, 0x64); /* SR3 bit 2 = WPS=1 */
    rtk_flash_init(&s, nor_io(&m));

    uint8_t *cur = malloc(0x200000);
    uint8_t *tgt = malloc(0x200000);
    memcpy(cur, m.mem, 0x200000);
    memcpy(tgt, m.mem, 0x200000);
    memset(tgt + 0x3000, 0xab, 4096);
    m.sector_locked[4] = false; /* untouched */
    m.sector_locked[5] = false; /* changed while already open */
    tgt[0x5000] ^= 1;

    UT_ASSERT_EQ_INT(rtk_flash_enter(&s), 0);
    UT_ASSERT_EQ_INT(rtk_flash_identify(&s, NULL), 0);
    UT_ASSERT_EQ_INT(rtk_flash_select_profile(&s, rtk_flash_profile("W25Q16JV-IQ")), 0);
    rtk_flash_allow_writes(&s, true);
    UT_ASSERT_EQ_INT(rtk_flash_unprotect(&s), 0);
    UT_ASSERT(s.saved_status.wps_individual_locks);

    RtkFlashStats stats;
    UT_ASSERT_EQ_INT(rtk_flash_write_diff(&s, cur, tgt, 0x200000, 128, 64, &stats, NULL, NULL), 0);
    UT_ASSERT_EQ_U64(stats.sectors_verified, 2u);
    UT_ASSERT_MEM_EQ(m.mem, tgt, 0x200000);
    UT_ASSERT_EQ_INT(rtk_flash_finish(&s), 0);
    UT_ASSERT_EQ_U64(m.global_locks, 0u);
    UT_ASSERT_EQ_U64(m.sector_unlocks, 1u);
    UT_ASSERT_EQ_U64(m.sector_locks, 1u);
    UT_ASSERT(m.sector_locked[3] && !m.sector_locked[4] && !m.sector_locked[5]);
    nor_free(&m);

    /* 2. GigaDevice with SR1=0xFC, SR2=0x40 (CMP=1). */
    const uint8_t gd[] = {0xc8, 0x40, 0x15};
    nor_init(&m, 0x200000, gd, 0xfc, 0x42, 0x00);
    memcpy(cur, m.mem, 0x200000);
    memcpy(tgt, m.mem, 0x200000);
    memset(tgt + 0x4000, 0x33, 4096);
    rtk_flash_init(&s, nor_io(&m));
    UT_ASSERT_EQ_INT(rtk_flash_enter(&s), 0);
    UT_ASSERT_EQ_INT(rtk_flash_identify(&s, NULL), 0);
    UT_ASSERT_EQ_INT(rtk_flash_select_profile(&s, rtk_flash_profile("GD25Q16C")), 0);
    rtk_flash_allow_writes(&s, true);
    UT_ASSERT_EQ_INT(rtk_flash_unprotect(&s), 0);
    UT_ASSERT_EQ_HEX(m.sr1, 0x00);
    UT_ASSERT_EQ_HEX(m.sr2, 0x02); /* CMP cleared, QE bit preserved */
    UT_ASSERT_EQ_INT(rtk_flash_write_diff(&s, cur, tgt, 0x200000, 256, 256, &stats, NULL, NULL), 0);
    UT_ASSERT_MEM_EQ(m.mem, tgt, 0x200000);
    UT_ASSERT_EQ_INT(rtk_flash_finish(&s), 0);
    UT_ASSERT_EQ_HEX(m.sr1, 0xfc);
    UT_ASSERT_EQ_HEX(m.sr2, 0x42);
    free(cur); free(tgt);
    nor_free(&m);
}

UTEST(flash_safety, wp_stuck_verify_mismatch_cancel_and_recover_reuse) {
    NorMock m; RtkFlashSession s;
    const uint8_t mx[] = {0xc2, 0x20, 0x15};

    /* 1. Hardware WP stuck prevents clearing BP bits -> aborts before any erase! */
    nor_init(&m, 0x200000, mx, 0xbc, 0, 0);
    m.force_wp_stuck = true;
    rtk_flash_init(&s, nor_io(&m));
    UT_ASSERT_EQ_INT(rtk_flash_enter(&s), 0);
    UT_ASSERT_EQ_INT(rtk_flash_identify(&s, NULL), 0);
    UT_ASSERT_EQ_INT(rtk_flash_select_profile(&s, rtk_flash_profile("MX25L1605D")), 0);
    rtk_flash_allow_writes(&s, true);
    UT_ASSERT_EQ_INT(rtk_flash_unprotect(&s), -1);
    UT_ASSERT_STR_CONTAINS(s.error, "protection remained");
    UT_ASSERT_EQ_U64(m.erases, 0u);
    UT_ASSERT_EQ_INT(rtk_flash_finish(&s), 0);
    nor_free(&m);

    /* 2. Verification mismatch aborts immediately and finish() still restores protection. */
    nor_init(&m, 0x200000, mx, 0xbc, 0, 0);
    m.force_verify_corrupt = true;
    uint8_t *cur = malloc(0x200000);
    uint8_t *tgt = malloc(0x200000);
    memcpy(cur, m.mem, 0x200000);
    memcpy(tgt, m.mem, 0x200000);
    memset(tgt + 0x1000, 0x11, 4096);
    memset(tgt + 0x2000, 0x22, 4096);
    rtk_flash_init(&s, nor_io(&m));
    UT_ASSERT_EQ_INT(rtk_flash_enter(&s), 0);
    UT_ASSERT_EQ_INT(rtk_flash_identify(&s, NULL), 0);
    UT_ASSERT_EQ_INT(rtk_flash_select_profile(&s, rtk_flash_profile("MX25L1605D")), 0);
    rtk_flash_allow_writes(&s, true);
    UT_ASSERT_EQ_INT(rtk_flash_unprotect(&s), 0);
    RtkFlashStats stats;
    UT_ASSERT_EQ_INT(rtk_flash_write_diff(&s, cur, tgt, 0x200000, 128, 128, &stats, NULL, NULL), -1);
    UT_ASSERT_STR_CONTAINS(s.error, "0x001005");
    UT_ASSERT_EQ_U64(stats.sectors_erased, 1u); /* stopped before 2nd sector */
    UT_ASSERT_EQ_INT(rtk_flash_rollback(&s, cur, m.capacity, 128, 128), -1);
    UT_ASSERT_EQ_INT(rtk_flash_finish(&s), -1);
    UT_ASSERT(s.image_unverified && s.protection_restored && !s.reset_attempted);
    UT_ASSERT_EQ_HEX(m.sr1, 0xbc);
    nor_free(&m);

    /* 3. Cancel after 1st sector completes 1st sector cleanly, stops before 2nd, re-protects & resets. */
    nor_init(&m, 0x200000, mx, 0xbc, 0, 0);
    m.cancel_after_erases = 1;
    memcpy(cur, m.mem, 0x200000);
    memcpy(tgt, m.mem, 0x200000);
    memset(tgt + 0x1000, 0x11, 4096);
    memset(tgt + 0x2000, 0x22, 4096);
    rtk_flash_init(&s, nor_io(&m));
    UT_ASSERT_EQ_INT(rtk_flash_enter(&s), 0);
    UT_ASSERT_EQ_INT(rtk_flash_identify(&s, NULL), 0);
    UT_ASSERT_EQ_INT(rtk_flash_select_profile(&s, rtk_flash_profile("MX25L1605D")), 0);
    rtk_flash_allow_writes(&s, true);
    UT_ASSERT_EQ_INT(rtk_flash_unprotect(&s), 0);
    UT_ASSERT_EQ_INT(rtk_flash_write_diff(&s, cur, tgt, 0x200000, 128, 128, &stats, NULL, NULL), -1);
    UT_ASSERT_EQ_U64(stats.sectors_verified, 1u); /* 1st sector verified cleanly */
    UT_ASSERT_MEM_EQ(m.mem + 0x1000, tgt + 0x1000, 4096);
    UT_ASSERT_MEM_EQ(m.mem + 0x2000, cur + 0x2000, 4096); /* 2nd sector untouched */
    UT_ASSERT_EQ_INT(rtk_flash_rollback(&s, cur, m.capacity, 128, 128), 0);
    UT_ASSERT_MEM_EQ(m.mem, cur, m.capacity);
    UT_ASSERT_EQ_INT(rtk_flash_finish(&s), 0);
    UT_ASSERT_EQ_HEX(m.sr1, 0xbc);
    UT_ASSERT(s.reset_confirmed);
    nor_free(&m);

    /* 4. Unaligned preserve ranges rejected; recover cannot reuse session. */
    RtkFlashRange bad_range = {0x1001, 0x1000};
    UT_ASSERT_EQ_INT(rtk_flash_apply_preserves(tgt, cur, 0x200000, &bad_range, 1), -1);
    UT_ASSERT_EQ_INT(rtk_flash_apply_preserves(NULL, cur, 0x200000, &bad_range, 1), -1);
    nor_init(&m, 0x200000, mx, 0xbc, 0, 0);
    m.regs[0x6f] = 0x92;
    rtk_flash_init(&s, nor_io(&m));
    UT_ASSERT_EQ_INT(rtk_flash_recover(&s), 0);
    UT_ASSERT_EQ_INT(rtk_flash_recover(&s), -1);
    UT_ASSERT_STR_CONTAINS(s.error, "already used");
    nor_free(&m);

    /* 5. Winbond legacy WPS=0 unlock + stuck-WP rejection; GigaDevice stuck-WP rejection. */
    const uint8_t wb[] = {0xef, 0x40, 0x15};
    nor_init(&m, 0x200000, wb, 0xfc, 0x40, 0x00); /* WPS=0 */
    rtk_flash_init(&s, nor_io(&m));
    UT_ASSERT_EQ_INT(rtk_flash_enter(&s), 0);
    UT_ASSERT_EQ_INT(rtk_flash_identify(&s, NULL), 0);
    UT_ASSERT_EQ_INT(rtk_flash_select_profile(&s, rtk_flash_profile("W25Q16JV-IQ")), 0);
    rtk_flash_allow_writes(&s, true);
    UT_ASSERT_EQ_INT(rtk_flash_unprotect(&s), 0);
    UT_ASSERT_EQ_HEX(m.sr1, 0x00);
    UT_ASSERT_EQ_INT(rtk_flash_finish(&s), 0);
    UT_ASSERT_EQ_HEX(m.sr1, 0xfc);
    nor_free(&m);

    nor_init(&m, 0x200000, wb, 0xfc, 0x40, 0x00);
    m.force_wp_stuck = true;
    rtk_flash_init(&s, nor_io(&m));
    UT_ASSERT_EQ_INT(rtk_flash_enter(&s), 0);
    UT_ASSERT_EQ_INT(rtk_flash_identify(&s, NULL), 0);
    UT_ASSERT_EQ_INT(rtk_flash_select_profile(&s, rtk_flash_profile("W25Q16JV-IQ")), 0);
    rtk_flash_allow_writes(&s, true);
    UT_ASSERT_EQ_INT(rtk_flash_unprotect(&s), -1);
    UT_ASSERT_STR_CONTAINS(s.error, "protection remained");
    UT_ASSERT_EQ_INT(rtk_flash_finish(&s), 0);
    nor_free(&m);

    const uint8_t gd[] = {0xc8, 0x40, 0x15};
    nor_init(&m, 0x200000, gd, 0xfc, 0x40, 0x00);
    m.force_wp_stuck = true;
    rtk_flash_init(&s, nor_io(&m));
    UT_ASSERT_EQ_INT(rtk_flash_enter(&s), 0);
    UT_ASSERT_EQ_INT(rtk_flash_identify(&s, NULL), 0);
    UT_ASSERT_EQ_INT(rtk_flash_select_profile(&s, rtk_flash_profile("GD25Q16C")), 0);
    rtk_flash_allow_writes(&s, true);
    UT_ASSERT_EQ_INT(rtk_flash_unprotect(&s), -1);
    UT_ASSERT_STR_CONTAINS(s.error, "protection remained");
    UT_ASSERT_EQ_INT(rtk_flash_finish(&s), 0);
    nor_free(&m);

    /* 6. Edge-case validation: unknown chip, bad IDs, bad args, page boundary split, reset retry. */
    const uint8_t unk[] = {0x1f, 0x85, 0x01};
    nor_init(&m, 0x200000, unk, 0, 0, 0);
    rtk_flash_init(&s, nor_io(&m));
    UT_ASSERT_EQ_INT(rtk_flash_enter(&s), 0);
    UT_ASSERT_EQ_INT(rtk_flash_identify(&s, NULL), 0);
    RtkFlashStatus st;
    UT_ASSERT_EQ_INT(rtk_flash_read_status(&s, &st), -1);
    rtk_flash_allow_writes(&s, true);
    UT_ASSERT_EQ_INT(rtk_flash_unprotect(&s), -1);
    UT_ASSERT_EQ_INT(rtk_flash_finish(&s), 0);
    nor_free(&m);

    nor_init(&m, 0x200000, mx, 0x00, 0, 0);
    rtk_flash_init(&s, nor_io(&m));
    m.regs[0x6f] = 0xff;
    UT_ASSERT_EQ_INT(rtk_flash_enter(&s), -1);
    m.regs[0x6f] = 0x81;
    UT_ASSERT_EQ_INT(rtk_flash_enter(&s), -1);
    m.regs[0x6f] = 0x00;
    UT_ASSERT_EQ_INT(rtk_flash_enter(&s), 0);
    UT_ASSERT_EQ_INT(rtk_flash_enter(&s), -1);
    UT_ASSERT_EQ_INT(rtk_flash_identify(&s, NULL), 0);
    UT_ASSERT_EQ_INT(rtk_flash_select_profile(&s, rtk_flash_profile("MX25L1605D")), 0);
    rtk_flash_allow_writes(&s, true);
    UT_ASSERT_EQ_INT(rtk_flash_unprotect(&s), 0);
    /* Invalid erase/program/read/write_diff args. */
    UT_ASSERT_EQ_INT(rtk_flash_erase_sector(&s, 0x123), -1);
    uint8_t small[300]; memset(small, 0x55, sizeof(small));
    UT_ASSERT_EQ_INT(rtk_flash_program_page(&s, 0, NULL, 10, 16), -1);
    UT_ASSERT_EQ_INT(rtk_flash_program_page(&s, 0, small, 0, 16), -1);
    UT_ASSERT_EQ_INT(rtk_flash_write_diff(&s, NULL, tgt, 0x200000, 128, 128, NULL, NULL, NULL), -1);
    UT_ASSERT_EQ_INT(rtk_flash_read_region(&s, 0, 0, 16, NULL, NULL), -1);
    m.regs[0x6c] = 0xff;
    UT_ASSERT_EQ_INT(rtk_flash_read_region(&s, 0, 16, 16, (RtkFlashDataSink)(void *)1, NULL), -1);
    m.regs[0x6c] = 0x45;
    /* Cross-256B-page program splits automatically without wrapping. */
    UT_ASSERT_EQ_INT(rtk_flash_erase_sector(&s, 0), 0);
    UT_ASSERT_EQ_INT(rtk_flash_program_page(&s, 0xf0, small, 32, 32), 0);
    UT_ASSERT_MEM_EQ(m.mem + 0xf0, small, 32);
    /* Reset retry after 1000ms when first EE fails and device stays in ISP. */
    UT_ASSERT_EQ_INT(rtk_flash_verify_image(&s, m.mem, m.capacity, 128), 0);
    m.reset_first_fails_and_stays_isp = true;
    UT_ASSERT_EQ_INT(rtk_flash_finish(&s), 0);
    UT_ASSERT_EQ_U64(m.resets, 2u);
    UT_ASSERT(s.reset_confirmed);
    nor_free(&m);

    /* Reset stuck returns error in cleanup_error. */
    nor_init(&m, 0x200000, mx, 0x00, 0, 0);
    m.reset_stuck = true;
    rtk_flash_init(&s, nor_io(&m));
    UT_ASSERT_EQ_INT(rtk_flash_enter(&s), 0);
    UT_ASSERT_EQ_INT(rtk_flash_finish(&s), -1);
    UT_ASSERT(!s.reset_confirmed);
    UT_ASSERT_STR_CONTAINS(s.cleanup_error, "was sent");
    nor_free(&m);

    free(cur); free(tgt);
}

UTEST(geometry, same_jedec_requires_marking_and_preserves_physical_neighbors) {
    const uint8_t id[] = {0xc2, 0x20, 0x15};
    const char *models[] = {"MX25L1605", "MX25L1605D"};
    const uint32_t physical[] = {65536, 4096};
    for (size_t n = 0; n < 2; ++n) {
        NorMock m; RtkFlashSession s;
        nor_init(&m, 0x200000, id, 0x9c, 0, 0);
        m.erase_size = physical[n]; /* Independent physical silicon model. */
        rtk_flash_init(&s, nor_io(&m));
        UT_ASSERT_EQ_INT(rtk_flash_enter(&s), 0);
        UT_ASSERT_EQ_INT(rtk_flash_identify(&s, NULL), 0);
        UT_ASSERT(s.chip.profile == NULL);
        rtk_flash_allow_writes(&s, true);
        unsigned writes = m.writes;
        UT_ASSERT_EQ_INT(rtk_flash_unprotect(&s), -1);
        UT_ASSERT_EQ_U64(m.writes, writes);
        rtk_flash_allow_writes(&s, false);
        UT_ASSERT_EQ_INT(rtk_flash_select_profile(&s, rtk_flash_profile(models[n])), 0);
        UT_ASSERT_EQ_INT(rtk_flash_select_profile(&s, rtk_flash_profile("W25Q16DV")), -1);
        UT_ASSERT(s.chip.profile == NULL);
        UT_ASSERT_EQ_INT(rtk_flash_select_profile(&s, rtk_flash_profile(models[n])), 0);
        rtk_flash_allow_writes(&s, true);
        UT_ASSERT_EQ_INT(rtk_flash_unprotect(&s), 0);
        uint8_t *cur = malloc(m.capacity), *target = malloc(m.capacity);
        memcpy(cur, m.mem, m.capacity); memcpy(target, cur, m.capacity);
        target[0x1b1ac] ^= 1; target[0x1d200] ^= 3;
        RtkFlashStats stats;
        UT_ASSERT_EQ_INT(rtk_flash_write_diff(&s, cur, target, m.capacity, 128, 128, &stats, NULL, NULL), 0);
        UT_ASSERT_EQ_U64(stats.sectors_erased, n == 0 ? 1u : 2u);
        UT_ASSERT_MEM_EQ(target, m.mem, m.capacity);
        UT_ASSERT_EQ_INT(rtk_flash_finish(&s), 0);
        free(target); free(cur); nor_free(&m);
    }
}

UTEST(protection, interrupted_unlock_restores_status_and_detects_ignored_restore) {
    const uint8_t mx[] = {0xc2, 0x20, 0x15};
    for (unsigned ignored = 0; ignored < 2; ++ignored) {
        NorMock m; RtkFlashSession s;
        nor_init(&m, 0x200000, mx, 0xbc, 0, 0);
        rtk_flash_init(&s, nor_io(&m));
        UT_ASSERT_EQ_INT(rtk_flash_enter(&s), 0);
        UT_ASSERT_EQ_INT(rtk_flash_identify(&s, NULL), 0);
        UT_ASSERT_EQ_INT(rtk_flash_select_profile(&s, rtk_flash_profile("MX25L1605D")), 0);
        rtk_flash_allow_writes(&s, true);
        m.fail_next_unlocked_status = !ignored;
        UT_ASSERT_EQ_INT(rtk_flash_unprotect(&s), ignored ? 0 : -1);
        UT_ASSERT_EQ_HEX(m.sr1, 0);
        m.force_wp_stuck = ignored;
        UT_ASSERT_EQ_INT(rtk_flash_finish(&s), ignored ? -1 : 0);
        UT_ASSERT_EQ_HEX(m.sr1, ignored ? 0 : 0xbc);
        UT_ASSERT(s.protection_restored == !ignored);
        UT_ASSERT(s.reset_attempted == !ignored);
        nor_free(&m);
    }
}

UTEST(winbond, wrong_status_register_lock_blocks_unlock_or_reset) {
    const RtkFlashProfile *profile = rtk_flash_profile("W25Q16JV-IQ");
    for (unsigned during_unlock = 0; during_unlock <= 1; ++during_unlock) {
        NorMock m;
        RtkFlashSession s;
        nor_init(&m, 0x200000, profile->jedec, 0xfc, 0x42, 0);
        rtk_flash_init(&s, nor_io(&m));
        UT_ASSERT_EQ_INT(rtk_flash_enter(&s), 0);
        UT_ASSERT_EQ_INT(rtk_flash_identify(&s, NULL), 0);
        UT_ASSERT_EQ_INT(rtk_flash_select_profile(&s, profile), 0);
        rtk_flash_allow_writes(&s, true);
        m.corrupt_sr2_lock = during_unlock != 0;
        UT_ASSERT_EQ_INT(rtk_flash_unprotect(&s), during_unlock ? -1 : 0);
        UT_ASSERT_EQ_INT(s.unlocked, !during_unlock);
        m.corrupt_sr2_lock = true;
        UT_ASSERT_EQ_INT(rtk_flash_finish(&s), -1);
        UT_ASSERT_EQ_HEX(s.saved_status.sr2, 0x42);
        UT_ASSERT_EQ_HEX(m.sr2, 0x43);
        UT_ASSERT(!s.protection_restored && s.protection_pending && !s.reset_attempted);
        UT_ASSERT(!m.erases && !m.programs);
        nor_free(&m);
    }
}

UTEST(winbond, status_depends_on_revision_and_ignored_relock_inhibits_reset) {
    const uint8_t wb[] = {0xef, 0x40, 0x15};
    NorMock m; RtkFlashSession s; RtkFlashStatus st;
    nor_init(&m, 0x200000, wb, 0xfc, 0x40, 0xff);
    rtk_flash_init(&s, nor_io(&m));
    UT_ASSERT_EQ_INT(rtk_flash_enter(&s), 0);
    UT_ASSERT_EQ_INT(rtk_flash_identify(&s, NULL), 0);
    UT_ASSERT_EQ_INT(rtk_flash_read_status(&s, &st), 0);
    UT_ASSERT(!st.has_sr3 && !st.wps_individual_locks);
    UT_ASSERT_EQ_INT(rtk_flash_select_profile(&s, rtk_flash_profile("W25Q16DV")), 0);
    UT_ASSERT_EQ_INT(rtk_flash_read_status(&s, &st), 0);
    UT_ASSERT_EQ_U64(m.sr3_reads, 0);
    UT_ASSERT_EQ_INT(rtk_flash_select_profile(&s, rtk_flash_profile("W25Q16JV-IQ")), 0);
    UT_ASSERT_EQ_INT(rtk_flash_read_status(&s, &st), -1);
    m.sr3 = 4;
    rtk_flash_allow_writes(&s, true);
    UT_ASSERT_EQ_INT(rtk_flash_unprotect(&s), 0);
    UT_ASSERT_EQ_INT(unlock_winbond_sector(&s, 0x11000), 0);
    UT_ASSERT(!m.sector_locked[16]);
    m.ignore_relock = true;
    UT_ASSERT_EQ_INT(rtk_flash_finish(&s), -1);
    UT_ASSERT(s.sector_lock_pending && !s.reset_attempted && !s.protection_restored);
    m.ignore_relock = false;
    UT_ASSERT_EQ_INT(rtk_flash_finish(&s), 0);
    UT_ASSERT(m.sector_locked[16] && s.reset_confirmed);
    nor_free(&m);
}

UTEST(recovery, lost_erase_ack_and_error_outside_updated_unit) {
    const uint8_t mx[] = {0xc2, 0x20, 0x15};
    for (unsigned lost_ack = 0; lost_ack < 2; ++lost_ack) {
        NorMock m; RtkFlashSession s;
        nor_init(&m, 0x200000, mx, 0xbc, 0, 0);
        rtk_flash_init(&s, nor_io(&m));
        UT_ASSERT_EQ_INT(rtk_flash_enter(&s), 0);
        UT_ASSERT_EQ_INT(rtk_flash_identify(&s, NULL), 0);
        UT_ASSERT_EQ_INT(rtk_flash_select_profile(&s, rtk_flash_profile("MX25L1605D")), 0);
        rtk_flash_allow_writes(&s, true);
        UT_ASSERT_EQ_INT(rtk_flash_unprotect(&s), 0);
        uint8_t *original = malloc(m.capacity), *target = malloc(m.capacity);
        memcpy(original, m.mem, m.capacity); memcpy(target, original, m.capacity);
        target[0x2000] ^= 2;
        m.lose_erase_ack = lost_ack;
        m.force_verify_corrupt = !lost_ack;
        m.corrupt_read_offset = 0x1f0000;
        RtkFlashStats stats;
        UT_ASSERT_EQ_INT(rtk_flash_write_diff(&s, original, target, m.capacity, 128, 128,
                                              &stats, NULL, NULL), -1);
        UT_ASSERT_EQ_U64(stats.sectors_verified, lost_ack ? 0u : 1u);
        UT_ASSERT_EQ_U64(m.erases, 1u);
        UT_ASSERT(s.image_unverified && !s.reset_attempted);
        m.force_verify_corrupt = false;
        UT_ASSERT_EQ_INT(rtk_flash_rollback(&s, original, m.capacity, 128, 128), 0);
        UT_ASSERT_MEM_EQ(m.mem, original, m.capacity);
        UT_ASSERT_EQ_INT(rtk_flash_finish(&s), 0);
        UT_ASSERT(s.reset_confirmed && s.protection_restored);
        free(original); free(target); nor_free(&m);
    }
}

static void fill_mx25l1606e_sfdp(uint8_t sfdp[256]) {
    memset(sfdp, 0xff, 256);
    /* JESD216 1.0 header + BFPT header at 0x30 (9 DWORDs) + Macronix table at 0x60 (4 DWORDs). */
    const uint8_t hdr[24] = {
        'S', 'F', 'D', 'P', 0x00, 0x01, 0x01, 0xff,
        0x00, 0x00, 0x01, 0x09, 0x30, 0x00, 0x00, 0xff,
        0xc2, 0x00, 0x01, 0x04, 0x60, 0x00, 0x00, 0xff
    };
    const uint8_t bfpt[36] = {
        0xe5, 0x20, 0xf1, 0xff, /* DW1: uniform 4 KiB erase, opcode 0x20 */
        0xff, 0xff, 0xff, 0x00, /* DW2: 16 Mbit = 2 MiB */
        0x44, 0xeb, 0x08, 0x6b, /* DW3 */
        0x08, 0x3b, 0x04, 0xbb, /* DW4 */
        0xfe, 0xff, 0xff, 0xff, /* DW5 */
        0xff, 0xff, 0x00, 0x00, /* DW6 */
        0xff, 0xff, 0x40, 0xeb, /* DW7 */
        0x0c, 0x20, 0x10, 0xd8, /* DW8: Type1 4KiB=0x20, Type2 64KiB=0xD8 */
        0x00, 0xff, 0x00, 0xff  /* DW9: unused */
    };
    const uint8_t mxic[16] = {
        0x00, 0x36, 0x00, 0x27, /* VCC max 3.6V, min 2.7V */
        0xf6, 0x4f, 0xff, 0xff, /* feature flags (Hold#=1, DPD=1, no SW reset) */
        0xfe, 0xcf, 0xff, 0xff, /* no WPSEL (bit 0=0), Secured OTP=1 */
        0xff, 0xff, 0xff, 0xff
    };
    memcpy(sfdp, hdr, sizeof(hdr));
    memcpy(sfdp + 0x30, bfpt, sizeof(bfpt));
    memcpy(sfdp + 0x60, mxic, sizeof(mxic));
}

UTEST(flash_probe, sfdp_rems_res_and_scur_decoding) {
    /* 1. MX25L1606E-like chip with JESD216 SFDP table (read-only session). */
    NorMock m; RtkFlashSession s; RtkFlashProbeInfo probe;
    const uint8_t mx[] = {0xc2, 0x20, 0x15};
    nor_init(&m, 0x200000, mx, 0xbc, 0, 0);
    m.scur = 0x00;
    m.has_sfdp = true;
    fill_mx25l1606e_sfdp(m.sfdp);
    rtk_flash_init(&s, nor_io(&m));

    UT_ASSERT_EQ_INT(rtk_flash_read_probe_info(&s, &probe), -1); /* not entered */
    UT_ASSERT_EQ_INT(rtk_flash_probe(&s, NULL), -1); /* NULL output */
    UT_ASSERT_EQ_INT(rtk_flash_enter(&s), 0);
    UT_ASSERT_EQ_INT(rtk_flash_read_probe_info(&s, &probe), -1); /* not identified */
    UT_ASSERT_EQ_INT(rtk_flash_identify(&s, NULL), 0);
    UT_ASSERT_EQ_INT(rtk_flash_read_status(&s, NULL), -1); /* NULL output */
    UT_ASSERT_EQ_INT(rtk_flash_read_probe_info(&s, NULL), -1); /* NULL output */

    UT_ASSERT_EQ_INT(rtk_flash_read_probe_info(&s, &probe), 0);
    UT_ASSERT(!s.write_enabled);
    UT_ASSERT_EQ_HEX(probe.rems[0], 0xc2);
    UT_ASSERT_EQ_HEX(probe.rems[1], 0x14);
    UT_ASSERT_EQ_HEX(probe.res, 0x14);
    UT_ASSERT(probe.has_scur);
    UT_ASSERT_EQ_HEX(probe.scur, 0x00);
    UT_ASSERT(probe.sfdp.supported);
    UT_ASSERT_EQ_INT(probe.sfdp.major_rev, 1);
    UT_ASSERT_EQ_INT(probe.sfdp.minor_rev, 0);
    UT_ASSERT_EQ_INT(probe.sfdp.header_count, 2);
    UT_ASSERT_EQ_HEX(probe.sfdp.bfpt_offset, 0x30);
    UT_ASSERT_EQ_INT(probe.sfdp.bfpt_dwords, 9);
    UT_ASSERT_EQ_U64(probe.sfdp.raw_bfpt_len, 36u);
    UT_ASSERT_EQ_U64(probe.sfdp.density_bytes, 0x200000u);
    UT_ASSERT(probe.sfdp.dword1_4k_uniform);
    UT_ASSERT_EQ_HEX(probe.sfdp.dword1_4k_opcode, 0x20);
    UT_ASSERT(probe.sfdp.erase_4k_20_confirmed);
    UT_ASSERT_EQ_U64(probe.sfdp.erase_type_count, 2u);
    UT_ASSERT_EQ_HEX(probe.sfdp.erase_types[0].opcode, 0x20);
    UT_ASSERT_EQ_U64(probe.sfdp.erase_types[0].size_bytes, 4096u);
    UT_ASSERT_EQ_HEX(probe.sfdp.erase_types[1].opcode, 0xd8);
    UT_ASSERT_EQ_U64(probe.sfdp.erase_types[1].size_bytes, 65536u);
    UT_ASSERT_EQ_U64(probe.sfdp.table_count, 2u);
    UT_ASSERT_EQ_HEX(probe.sfdp.tables[0].id_lsb, 0x00);
    UT_ASSERT_EQ_U64(probe.sfdp.tables[0].raw_data_len, 36u);
    UT_ASSERT_EQ_HEX(probe.sfdp.tables[1].id_lsb, 0xc2);
    UT_ASSERT_EQ_INT(probe.sfdp.tables[1].major_rev, 1);
    UT_ASSERT_EQ_INT(probe.sfdp.tables[1].minor_rev, 0);
    UT_ASSERT_EQ_INT(probe.sfdp.tables[1].dwords, 4);
    UT_ASSERT_EQ_HEX(probe.sfdp.tables[1].offset, 0x60);
    UT_ASSERT_EQ_U64(probe.sfdp.tables[1].raw_data_len, 16u);
    UT_ASSERT_EQ_HEX(probe.sfdp.tables[1].raw_data[1], 0x36);
    UT_ASSERT_EQ_HEX(probe.sfdp.tables[1].raw_data[3], 0x27);
    UT_ASSERT_EQ_INT(rtk_flash_finish(&s), 0);
    nor_free(&m);

    /* 2. Older MX25L1605 without SFDP and floating 0xFF on RDSCUR. */
    nor_init(&m, 0x200000, mx, 0x9c, 0, 0);
    m.scur = 0xff;
    m.has_sfdp = false;
    rtk_flash_init(&s, nor_io(&m));
    UT_ASSERT_EQ_INT(rtk_flash_enter(&s), 0);
    UT_ASSERT_EQ_INT(rtk_flash_identify(&s, NULL), 0);
    UT_ASSERT_EQ_INT(rtk_flash_read_probe_info(&s, &probe), 0);
    UT_ASSERT(probe.has_scur);
    UT_ASSERT_EQ_HEX(probe.scur, 0xff);
    UT_ASSERT(!probe.sfdp.supported);
    UT_ASSERT(!probe.sfdp.erase_4k_20_confirmed);
    UT_ASSERT_EQ_INT(rtk_flash_finish(&s), 0);
    nor_free(&m);

    /* 3. Non-Macronix chip skips RDSCUR (0x2B). */
    const uint8_t wb[] = {0xef, 0x40, 0x15};
    nor_init(&m, 0x200000, wb, 0x00, 0x00, 0x00);
    rtk_flash_init(&s, nor_io(&m));
    UT_ASSERT_EQ_INT(rtk_flash_enter(&s), 0);
    UT_ASSERT_EQ_INT(rtk_flash_identify(&s, NULL), 0);
    UT_ASSERT_EQ_INT(rtk_flash_read_probe_info(&s, &probe), 0);
    UT_ASSERT(!probe.has_scur);
    UT_ASSERT_EQ_HEX(probe.rems[0], 0xef);
    UT_ASSERT_EQ_HEX(probe.rems[1], 0x14);
    UT_ASSERT_EQ_INT(rtk_flash_finish(&s), 0);
    nor_free(&m);

    /* 4. Parser edge cases: NULL args, bit-31 density, non-uniform DW1, non-BFPT header, >64B clamp. */
    RtkSfdpInfo info;
    uint8_t hdr[16] = {'S', 'F', 'D', 'P', 0x06, 0x01, 0x00, 0xff,
                       0x00, 0x06, 0x01, 0x14, 0x30, 0x00, 0x00, 0xff};
    uint8_t big_bfpt[80];
    memset(big_bfpt, 0, sizeof(big_bfpt));
    big_bfpt[0] = 0x00; big_bfpt[1] = 0xff; /* hybrid/non-uniform DW1 -> must NOT confirm uniform 4K */
    big_bfpt[4] = big_bfpt[5] = big_bfpt[6] = 0xff; /* linear 16 Mbit */
    big_bfpt[28] = 0x0c; big_bfpt[29] = 0x20; /* 4 KiB = 0x20 in DW8 alone is not uniform */
    UT_ASSERT_EQ_INT(rtk_flash_parse_sfdp(NULL, big_bfpt, sizeof(big_bfpt), &info), -1);
    UT_ASSERT_EQ_INT(rtk_flash_parse_sfdp(hdr, big_bfpt, sizeof(big_bfpt), NULL), -1);
    UT_ASSERT_EQ_INT(rtk_flash_parse_sfdp(hdr, big_bfpt, sizeof(big_bfpt), &info), 0);
    UT_ASSERT_EQ_U64(info.raw_bfpt_len, 64u);
    UT_ASSERT_EQ_U64(info.density_bytes, 0x200000u);
    UT_ASSERT(!info.erase_4k_20_confirmed);
    UT_ASSERT_EQ_U64(rtk_sfdp_uniform_erase20(&info, 0x200000u), 0u);

    /* Uniform DW1 + matching DW8 confirms 4 KiB 0x20. */
    big_bfpt[0] = 0xe5; big_bfpt[1] = 0x20;
    UT_ASSERT_EQ_INT(rtk_flash_parse_sfdp(hdr, big_bfpt, sizeof(big_bfpt), &info), 0);
    UT_ASSERT(info.erase_4k_20_confirmed);
    UT_ASSERT_EQ_U64(rtk_sfdp_uniform_erase20(&info, 0x200000u), 4096u);

    /* Conflicting second 0x20 erase size invalidates uniform 4 KiB confirmation. */
    big_bfpt[30] = 0x10; big_bfpt[31] = 0x20;
    UT_ASSERT_EQ_INT(rtk_flash_parse_sfdp(hdr, big_bfpt, sizeof(big_bfpt), &info), 0);
    UT_ASSERT(!info.erase_4k_20_confirmed);

    hdr[8] = 0xc2; /* vendor header instead of BFPT */
    UT_ASSERT_EQ_INT(rtk_flash_parse_sfdp(hdr, big_bfpt, sizeof(big_bfpt), &info), 0);
    UT_ASSERT(info.supported);
    UT_ASSERT_EQ_U64(info.raw_bfpt_len, 0u);
    UT_ASSERT(!info.erase_4k_20_confirmed);

    /* Erase slot with opcode 0x20 and size_exp >= 32 conflicts with uniform 4 KiB 0x20. */
    uint8_t bad_exp_hdr[16] = {'S','F','D','P',0x00,0x01,0x00,0xff, 0x00,0x00,0x01,0x09, 0x30,0x00,0x00,0xff};
    uint8_t bad_exp_bfpt[36];
    memcpy(bad_exp_bfpt, big_bfpt, sizeof(bad_exp_bfpt));
    bad_exp_bfpt[28] = 0x0c; bad_exp_bfpt[29] = 0x20;
    bad_exp_bfpt[30] = 0x20; bad_exp_bfpt[31] = 0x20; /* size_exp = 32, opcode = 0x20 */
    UT_ASSERT_EQ_INT(rtk_flash_parse_sfdp(bad_exp_hdr, bad_exp_bfpt, sizeof(bad_exp_bfpt), &info), 0);
    UT_ASSERT(!info.erase_4k_20_confirmed);

    /* 5. WRSR WIP polling waits cleanly for non-volatile SR write cycle, and SFDP-capable Macronix markings cross-check vendor table. */
    nor_init(&m, 0x200000, mx, 0xbc, 0, 0);
    m.status_write_ms = 50;
    m.has_sfdp = true;
    fill_mx25l1606e_sfdp(m.sfdp);
    rtk_flash_init(&s, nor_io(&m));
    UT_ASSERT_EQ_INT(rtk_flash_enter(&s), 0);
    UT_ASSERT_EQ_INT(rtk_flash_identify(&s, NULL), 0);
    UT_ASSERT_EQ_INT(rtk_flash_read_probe_info(&s, &probe), 0);
    UT_ASSERT(rtk_flash_marking_fits(rtk_flash_profile("MX25L1606E"), &probe.sfdp, 0x200000u));
    UT_ASSERT(!rtk_flash_marking_fits(rtk_flash_profile("MX25V1606F"), &probe.sfdp, 0x200000u));
    UT_ASSERT(!rtk_flash_marking_fits(rtk_flash_profile("MX25V16066"), &probe.sfdp, 0x200000u));
    UT_ASSERT(!rtk_flash_marking_fits(rtk_flash_profile("MX25L1605D"), &probe.sfdp, 0x200000u));
    /* Flipping vendor table to 2.3V + SW reset matches MX25V16066 only. */
    probe.sfdp.tables[1].raw_data[3] = 0x23;
    probe.sfdp.tables[1].raw_data[4] = 0xfc;
    UT_ASSERT(rtk_flash_marking_fits(rtk_flash_profile("MX25V16066"), &probe.sfdp, 0x200000u));
    UT_ASSERT(!rtk_flash_marking_fits(rtk_flash_profile("MX25V1606F"), &probe.sfdp, 0x200000u));
    /* WPSEL=1 (individual lock bit) rejected on all Macronix SFDP profiles. */
    probe.sfdp.tables[1].raw_data[8] |= 0x01;
    UT_ASSERT(!rtk_flash_marking_fits(rtk_flash_profile("MX25V16066"), &probe.sfdp, 0x200000u));
    /* Complete 2-table SFDP without a Macronix 0xC2 table is a conflict, not incomplete. */
    probe.sfdp.tables[1].id_lsb = 0x84;
    UT_ASSERT_EQ_INT(rtk_flash_check_marking(rtk_flash_profile("MX25L1606E"), &probe.sfdp, 0x200000u),
                     RTK_MARKING_CONFLICT);
    /* A partial BFPT capture is incomplete; a complete 1-table SFDP with no vendor table conflicts. */
    probe.sfdp.table_count = 1;
    const RtkFlashProfile *marked = rtk_flash_profile("MX25L1606E");
    for (uint16_t headers = 1; headers <= 2; ++headers) {
        probe.sfdp.header_count = headers;
        UT_ASSERT_EQ_U64(rtk_sfdp_uniform_erase20(&probe.sfdp, 0x200000u), 4096);
        UT_ASSERT_EQ_INT(rtk_flash_check_marking(marked, &probe.sfdp, 0x200000u),
                         headers == 1 ? RTK_MARKING_CONFLICT : RTK_MARKING_INCOMPLETE);
        UT_ASSERT_EQ_INT(rtk_flash_resolve_profile(&s, &probe, marked), -1);
        UT_ASSERT(!s.chip.profile);
        UT_ASSERT_EQ_INT(rtk_flash_resolve_profile(&s, &probe, NULL), 0);
        UT_ASSERT(!s.chip.profile);
    }

    /* Stale session error must not mask an invalid SFDP table header error. */
    uint8_t saved_off[3];
    memcpy(saved_off, m.sfdp + 12, 3);
    m.sfdp[12] = 0xff; m.sfdp[13] = 0xff; m.sfdp[14] = 0xff; /* offset + dwords*4 overflows 24-bit space */
    snprintf(s.error, sizeof(s.error), "stale previous error");
    RtkFlashProbeInfo bad_probe;
    memset(&bad_probe, 0xaa, sizeof(bad_probe));
    UT_ASSERT_EQ_INT(rtk_flash_read_probe_info(&s, &bad_probe), -1);
    UT_ASSERT_STR_CONTAINS(s.error, "Invalid or unreadable SFDP");
    memcpy(m.sfdp + 12, saved_off, 3);

    UT_ASSERT_EQ_INT(rtk_flash_read_probe_info(&s, &probe), 0);
    UT_ASSERT_EQ_INT(rtk_flash_resolve_profile(&s, &probe, rtk_flash_profile("MX25L1606E")), 0);
    rtk_flash_allow_writes(&s, true);
    UT_ASSERT_EQ_INT(rtk_flash_unprotect(&s), 0);
    UT_ASSERT_EQ_HEX(m.sr1, 0x00);
    UT_ASSERT_EQ_INT(rtk_flash_finish(&s), 0);
    UT_ASSERT_EQ_HEX(m.sr1, 0xbc);
    UT_ASSERT(s.protection_restored && s.reset_confirmed);
    nor_free(&m);
}

UTEST(protection, cancellation_during_g32x_status_write) {
    const uint8_t id[] = {0xc2, 0x20, 0x15};
    for (unsigned stalled = 0; stalled <= 1; ++stalled) {
        NorMock m;
        RtkFlashSession s;
        RtkFlashProbeInfo probe;
        nor_init(&m, 0x200000, id, 0xbc, 0, 0);
        m.has_sfdp = true;
        load_g32x_sfdp(m.sfdp);
        rtk_flash_init(&s, nor_io(&m));
        UT_ASSERT_EQ_INT(rtk_flash_enter(&s), 0);
        UT_ASSERT_EQ_INT(rtk_flash_identify(&s, NULL), 0);
        UT_ASSERT_EQ_INT(rtk_flash_read_probe_info(&s, &probe), 0);
        UT_ASSERT_EQ_INT(rtk_flash_resolve_profile(&s, &probe, NULL), 0);
        rtk_flash_allow_writes(&s, true);

        m.status_write_ms = 150;
        m.cancel_while_flash_busy = true;
        UT_ASSERT_EQ_INT(rtk_flash_unprotect(&s), -1);
        UT_ASSERT(m.cancel && s.protection_pending && m.time < m.flash_busy_until);
        UT_ASSERT_EQ_HEX(m.sr1, 0);
        if (stalled) {
            /* If WIP outlasts cleanup, a later attempt must still restore protection. */
            m.flash_busy_until = m.time + 20000;
            UT_ASSERT_EQ_INT(rtk_flash_finish(&s), -1);
            UT_ASSERT_STR_CONTAINS(s.cleanup_error, "WIP");
            UT_ASSERT(s.protection_pending && !s.protection_restored && !s.reset_attempted);
            UT_ASSERT_EQ_HEX(m.sr1, 0);
            m.flash_busy_until = m.time + 150;
        }
        UT_ASSERT_EQ_INT(rtk_flash_finish(&s), 0);
        UT_ASSERT_EQ_HEX(m.nv_sr1, 0xbc);
        UT_ASSERT_EQ_HEX(m.sr1, 0xbc);
        UT_ASSERT(s.protection_restored && s.reset_confirmed && !s.protection_pending);
        UT_ASSERT_EQ_U64(m.erases, 0);
        UT_ASSERT_EQ_U64(m.programs, 0);
        nor_free(&m);
    }
}

UTEST(protection, temporary_unlock_preserves_power_on_status) {
    const char *models[] = {"W25Q16DV", "W25Q16JV-IQ", "GD25Q16C"};
    for (size_t i = 0; i < sizeof(models) / sizeof(models[0]); ++i) {
        const RtkFlashProfile *profile = rtk_flash_profile(models[i]);
        NorMock m;
        RtkFlashSession s;
        nor_init(&m, 0x200000, profile->jedec, 0x1c, 0x02, 0);
        /* Another application previously configured volatile protection. */
        m.sr1 = 0x08;
        m.sr2 = 0x42;
        rtk_flash_init(&s, nor_io(&m));
        UT_ASSERT_EQ_INT(rtk_flash_enter(&s), 0);
        UT_ASSERT_EQ_INT(rtk_flash_identify(&s, NULL), 0);
        UT_ASSERT_EQ_INT(rtk_flash_select_profile(&s, profile), 0);
        rtk_flash_allow_writes(&s, true);
        UT_ASSERT_EQ_INT(rtk_flash_unprotect(&s), 0);
        UT_ASSERT_EQ_HEX(m.sr1, 0);
        UT_ASSERT_EQ_HEX(m.sr2, 0x02);
        UT_ASSERT_EQ_HEX(m.regs[0x62], 0x06);
        UT_ASSERT_EQ_HEX(m.regs[0x63], 0x50);
        UT_ASSERT_EQ_INT(write_checked(&s, 0x62, 0x50), -1);
        UT_ASSERT_EQ_INT(write_checked(&s, 0x63, 0x06), -1);
        /* Reject the nonvolatile prefix during both unlocking and cleanup. */
        for (unsigned cleanup = 0; cleanup <= 1; ++cleanup) {
            s.cleaning_up = cleanup != 0;
            UT_ASSERT_EQ_INT(write_checked(&s, 0x60, 0x70), -1);
            UT_ASSERT_EQ_INT(write_checked(&s, 0x60, 0x71), -1);
        }
        s.cleaning_up = false;
        /* A power cut here would reload these two nonvolatile bytes. */
        UT_ASSERT_EQ_HEX(m.nv_sr1, 0x1c);
        UT_ASSERT_EQ_HEX(m.nv_sr2, 0x02);
        UT_ASSERT_EQ_INT(rtk_flash_finish(&s), 0);
        UT_ASSERT_EQ_HEX(m.sr1, 0x08);
        UT_ASSERT_EQ_HEX(m.sr2, 0x42);
        UT_ASSERT_EQ_HEX(m.nv_sr1, 0x1c);
        UT_ASSERT_EQ_HEX(m.nv_sr2, 0x02);
        nor_free(&m);
    }
}

UTEST(recovery, rollback_waits_for_busy_nor_before_checking_identity) {
    const uint8_t id[] = {0xc2, 0x20, 0x15};
    NorMock m;
    RtkFlashSession s;
    nor_init(&m, 0x200000, id, 0xbc, 0, 0);
    rtk_flash_init(&s, nor_io(&m));
    UT_ASSERT_EQ_INT(rtk_flash_enter(&s), 0);
    UT_ASSERT_EQ_INT(rtk_flash_identify(&s, NULL), 0);
    UT_ASSERT_EQ_INT(rtk_flash_select_profile(&s, rtk_flash_profile("MX25L1605D")), 0);
    uint8_t *original = malloc(m.capacity);
    UT_ASSERT_NOT_NULL(original);
    memcpy(original, m.mem, m.capacity);
    rtk_flash_allow_writes(&s, true);
    UT_ASSERT_EQ_INT(rtk_flash_unprotect(&s), 0);
    m.lose_erase_ack = true;
    m.erase_ms_after_lost_ack = 150;
    UT_ASSERT_EQ_INT(rtk_flash_erase_sector(&s, 0x2000), -1);
    UT_ASSERT(s.image_unverified && m.time < m.flash_busy_until);
    UT_ASSERT_EQ_INT(rtk_flash_rollback(&s, original, m.capacity, 128, 128), 0);
    UT_ASSERT_EQ_U64(m.erases, 2);
    UT_ASSERT_MEM_EQ(m.mem, original, m.capacity);
    UT_ASSERT(!s.image_unverified);

    m.lose_erase_ack = true;
    UT_ASSERT_EQ_INT(rtk_flash_erase_sector(&s, 0x2000), -1);
    m.id[0] = 0xef;
    UT_ASSERT_EQ_INT(rtk_flash_rollback(&s, original, m.capacity, 128, 128), -1);
    UT_ASSERT_STR_CONTAINS(s.error, "identity changed");
    UT_ASSERT_EQ_U64(m.erases, 3);
    UT_ASSERT(s.image_unverified && !s.reset_attempted);
    free(original);
    nor_free(&m);
}

UTEST(flash_probe, marked_macronix_checks_vendor_table_by_full_id) {
    const uint8_t id[] = {0xc2, 0x20, 0x15};
    const RtkFlashProfile *correct = rtk_flash_profile("MX25V1606F");
    const RtkFlashProfile *wrong = rtk_flash_profile("MX25V16066");
    NorMock m;
    RtkFlashSession s;
    RtkFlashProbeInfo probe;
    nor_init(&m, 0x200000, id, 0xbc, 0, 0);
    m.has_sfdp = true;
    load_g32x_sfdp(m.sfdp);
    m.sfdp[6] = 2;
    memcpy(m.sfdp + 24, m.sfdp + 16, 8);
    /* A different 16-bit ID ends in C2 and contains unrelated parameters. */
    m.sfdp[20] = 0x80;
    m.sfdp[23] = 0x01;
    rtk_flash_init(&s, nor_io(&m));
    UT_ASSERT_EQ_INT(rtk_flash_enter(&s), 0);
    UT_ASSERT_EQ_INT(rtk_flash_identify(&s, NULL), 0);
    UT_ASSERT_EQ_INT(rtk_flash_read_probe_info(&s, &probe), 0);
    UT_ASSERT_EQ_U64(probe.sfdp.table_count, 3);
    UT_ASSERT_EQ_INT(rtk_flash_resolve_profile(&s, &probe, correct), 0);
    UT_ASSERT(s.chip.profile == correct);
    UT_ASSERT_EQ_INT(rtk_flash_resolve_profile(&s, &probe, wrong), -1);
    UT_ASSERT_NULL(s.chip.profile);
    m.sfdp[16] = 0x84; /* A standard optional parameter table precedes the vendor table. */
    m.sfdp[23] = 0xff;
    UT_ASSERT_EQ_INT(rtk_flash_read_probe_info(&s, &probe), 0);
    UT_ASSERT_EQ_INT(rtk_flash_resolve_profile(&s, &probe, wrong), -1);
    m.sfdp[26] = 2; /* Unknown vendor table layout. */
    UT_ASSERT_EQ_INT(rtk_flash_read_probe_info(&s, &probe), 0);
    UT_ASSERT_EQ_INT(rtk_flash_resolve_profile(&s, &probe, correct), -1);
    m.sfdp[26] = 1;
    m.sfdp[27] = 2; /* The real vendor header now declares only eight bytes. */
    UT_ASSERT_EQ_INT(rtk_flash_read_probe_info(&s, &probe), 0);
    UT_ASSERT_EQ_INT(rtk_flash_resolve_profile(&s, &probe, correct), -1);
    UT_ASSERT_EQ_INT(rtk_flash_finish(&s), 0);
    UT_ASSERT_EQ_U64(m.erases, 0);
    UT_ASSERT_EQ_U64(m.programs, 0);
    nor_free(&m);
}

UTEST(sfdp, density_encoding_boundaries) {
    uint8_t capture[256];
    load_g32x_sfdp(capture);
    RtkSfdpInfo info;
    const struct { uint32_t dw2, bytes; } cases[] = {
        {0x00ffffff, 0x200000}, {0x7fffffff, 0x10000000}, {0x00fffffe, 0},
        {0x80000000, 0}, {0x80000018, 0}, {0x8000001f, 0},
        {0x80000020, 0x20000000}, {0x80000021, 0x40000000}, {0x80000022, 0x80000000},
        {0x80000023, 0}, {0xffffffff, 0}
    };
    for (size_t i = 0; i < sizeof(cases) / sizeof(cases[0]); ++i) {
        for (unsigned j = 0; j < 4; ++j) capture[0x34 + j] = (uint8_t)(cases[i].dw2 >> (8*j));
        UT_ASSERT_EQ_INT(rtk_flash_parse_sfdp(capture, capture + 0x30, 36, &info), 0);
        UT_ASSERT_EQ_U64(info.density_bytes, cases[i].bytes);
        UT_ASSERT((rtk_sfdp_capacity_error(&info, 0x200000) == NULL) == (cases[i].bytes == 0x200000));
        UT_ASSERT(info.erase_4k_20_confirmed == (cases[i].bytes != 0));
    }
}

enum RollbackFault { STUCK_SECTOR, LOST_BUS, STUCK_THEN_LOST, REPLACED_DEVICE, STUCK_BUSY, RELOCK_FAILURE };

static void exercise_rollback_fault(enum RollbackFault fault) {
    const uint8_t id[] = {0xef, 0x40, 0x15};
    const uint32_t units[] = {0x2000, 0x4000, 0x6000};
    NorMock m;
    RtkFlashSession s;
    nor_init(&m, 0x200000, id, 0, 0, 4); /* individual Winbond locks */
    rtk_flash_init(&s, nor_io(&m));
    UT_ASSERT_EQ_INT(rtk_flash_enter(&s), 0);
    UT_ASSERT_EQ_INT(rtk_flash_identify(&s, NULL), 0);
    UT_ASSERT_EQ_INT(rtk_flash_select_profile(&s, rtk_flash_profile("W25Q16JV-IQ")), 0);
    rtk_flash_allow_writes(&s, true);
    UT_ASSERT_EQ_INT(rtk_flash_unprotect(&s), 0);
    uint8_t *original = malloc(m.capacity), *target = malloc(m.capacity);
    UT_ASSERT_NOT_NULL(original);
    UT_ASSERT_NOT_NULL(target);
    memcpy(original, m.mem, m.capacity);
    memcpy(target, original, m.capacity);
    for (unsigned i = 0; i < 3; ++i) target[units[i]] ^= 1;
    /* Fail the full-image comparison after all three changed units verified. */
    m.force_verify_corrupt = true;
    m.corrupt_read_offset = 0x10001;
    RtkFlashStats stats;
    UT_ASSERT_EQ_INT(rtk_flash_write_diff(&s, original, target, m.capacity, 128, 128, &stats, NULL, NULL), -1);
    UT_ASSERT_EQ_U64(stats.sectors_verified, 3);
    m.force_verify_corrupt = false;
    if (fault != LOST_BUS) m.stuck_erase_address = units[0];
    if (fault == LOST_BUS) m.disconnect_at = units[0];
    if (fault == STUCK_THEN_LOST) m.disconnect_at = units[1];
    m.replace_chip_on_stuck_read = fault == REPLACED_DEVICE;
    m.busy_on_stuck_read = fault == STUCK_BUSY;
    m.ignore_relock = fault == RELOCK_FAILURE;
    UT_ASSERT_EQ_INT(rtk_flash_rollback(&s, original, m.capacity, 128, 128), -1);
    UT_ASSERT_EQ_U64(s.rollback_mismatched_units, fault == LOST_BUS ? 0 : 1);
    if (fault != LOST_BUS) {
        UT_ASSERT_EQ_U64(s.rollback_first_mismatch_unit, units[0]);
        UT_ASSERT(m.mem[units[0]] != original[units[0]]);
    }
    if (fault == STUCK_SECTOR) {
        UT_ASSERT_EQ_U64(m.erases, 6);
        UT_ASSERT_MEM_EQ(m.mem + units[1], original + units[1], 4096);
        UT_ASSERT_MEM_EQ(m.mem + units[2], original + units[2], 4096);
        for (unsigned i = 0; i < 3; ++i) UT_ASSERT(m.sector_locked[nor_lock_index(&m, units[i])]);
    } else {
        UT_ASSERT_EQ_U64(m.erases, fault == STUCK_THEN_LOST ? 5 : 4);
        UT_ASSERT_MEM_EQ(m.mem + units[2], target + units[2], 4096);
        const char *reason = "I2C read failed";
        if (fault == REPLACED_DEVICE) reason = "identity changed";
        if (fault == STUCK_BUSY) reason = "Timeout waiting for flash WIP";
        if (fault == RELOCK_FAILURE) reason = "lock was not restored";
        UT_ASSERT_STR_CONTAINS(s.error, reason);
    }
    unsigned writes_before_cleanup = m.writes, locks_before_cleanup = m.sector_locks;
    UT_ASSERT_EQ_INT(rtk_flash_finish(&s), -1);
    UT_ASSERT(s.image_unverified && !s.reset_attempted && !m.resets);
    if (m.disconnected) UT_ASSERT_EQ_U64(m.writes, writes_before_cleanup);
    if (fault == REPLACED_DEVICE) {
        UT_ASSERT_EQ_U64(m.sector_locks, locks_before_cleanup);
        UT_ASSERT(s.protection_pending && !s.protection_restored);
    }
    free(target);
    free(original);
    nor_free(&m);
}

UTEST(recovery, local_sector_failure_restores_other_units) { exercise_rollback_fault(STUCK_SECTOR); }
UTEST(recovery, disconnect_stops_rollback_immediately) { exercise_rollback_fault(LOST_BUS); }
UTEST(recovery, disconnect_after_a_local_failure_stops_remaining_writes) { exercise_rollback_fault(STUCK_THEN_LOST); }
UTEST(recovery, identity_change_after_a_local_failure_stops_remaining_writes) { exercise_rollback_fault(REPLACED_DEVICE); }
UTEST(recovery, busy_timeout_after_a_local_failure_stops_remaining_writes) { exercise_rollback_fault(STUCK_BUSY); }
UTEST(recovery, unconfirmed_sector_lock_stops_remaining_writes) { exercise_rollback_fault(RELOCK_FAILURE); }

UTEST_MAIN()
