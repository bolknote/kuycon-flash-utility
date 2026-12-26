#include "rtk_flash.h"
#include "rtk_fifo.h"
#include <stdarg.h>
#include <stdio.h>
#include <string.h>

static int fail(RtkFlashSession *s, const char *format, ...) {
    va_list args;
    va_start(args, format);
    vsnprintf(s->error, sizeof(s->error), format, args);
    va_end(args);
    return -1;
}

static int check_cancel(RtkFlashSession *s) {
    if (!s->cleaning_up && !s->in_atomic_op && s->io.cancelled && s->io.cancelled(s->io.context))
        return fail(s, "Interrupted; attempting safe shutdown.");
    return 0;
}

static int read_bytes(RtkFlashSession *s, uint8_t reg, uint8_t *p, size_t n) {
    if (check_cancel(s)) return -1;
    if (!p || n == 0 || n > RTK_FLASH_MAX_CHUNK)
        return fail(s, "Invalid read length.");
    if (s->io.read(s->io.context, reg, p, n))
        return fail(s, "I2C read failed at register %02X, length %zu.", reg, n);
    return check_cancel(s);
}

static int read_reg(RtkFlashSession *s, uint8_t reg, uint8_t *value) {
    return read_bytes(s, reg, value, 1);
}

static int read_reg_nocancel(RtkFlashSession *s, uint8_t reg, uint8_t *value) {
    if (s->io.read(s->io.context, reg, value, 1))
        return fail(s, "I2C read failed at register %02X.", reg);
    return 0;
}

/* FF60 selects the status-write prefix register and payload length.
 * Modes 0x68/0x70 use WREN in FF62. Modes 0x88/0x90 use EWSR in FF63.
 * Bit 0 starts the prepared transaction. */
static uint8_t status_write_control(const RtkFlashChip *chip) {
    if (chip->ewsr_opcode == 0x50) return chip->has_sr2 ? 0x90 : 0x88;
    return chip->has_sr2 ? 0x70 : 0x68;
}

/* Central fail-closed policy gate for all single-byte register writes.
 * Chip erase opcodes (0xC7, 0x60) are unconditionally rejected. */
static int write_checked(RtkFlashSession *s, uint8_t reg, uint8_t value) {
    if (check_cancel(s)) return -1;
    bool allowed = false;
    bool status_control = reg == 0x60 && s->chip.profile &&
                          (value & 0xfeu) == status_write_control(&s->chip);

    if (reg == 0x6f && value == 0x81 && s->entry_attempted && !s->entered)
        allowed = true;
    if (s->cleaning_up && (s->entry_attempted || s->recover_attempted) &&
        reg == 0xee && (value & 0x02))
        allowed = true;

    if (s->entered && !s->cleaning_up) {
        switch (reg) {
            case 0x60:
                if (value == 0x46 || value == 0x47 || value == 0x42 || value == 0x43 ||
                    value == 0x5e || value == 0x5f)
                    allowed = true;
                else if (s->write_enabled &&
                         (status_control || value == 0x78 || value == 0x79 || value == 0x5a || value == 0x5b ||
                          value == 0x20 || value == 0x21 ||
                          value == 0xb8 || value == 0xb9))
                    allowed = true;
                break;
            case 0x61:
                if (value == 0x9f || value == 0x90 || value == 0xab || value == 0x5a ||
                    value == 0x05 || value == 0x35 || value == 0x15 || value == 0x2b ||
                    value == 0xff)
                    allowed = true;
                else if (s->write_enabled &&
                         (value == 0x01 || value == 0x04 ||
                          value == 0x20 || value == 0x39 || value == 0x36 || value == 0x3d))
                    allowed = true;
                break;
            case 0x62:
                allowed = s->write_enabled && value == 0x06;
                break;
            case 0x63:
                allowed = s->write_enabled && s->chip.profile && value == s->chip.ewsr_opcode &&
                          (value == 0x06 || value == 0x50);
                break;
            case 0x64:
            case 0x65:
            case 0x66:
                allowed = true;
                break;
            case 0x6a:
                allowed = value == 0x03;
                break;
            case 0x6b:
                allowed = s->write_enabled && value == 0x0b;
                break;
            case 0x6c:
                allowed = (value & 0xc0) == 0;
                break;
            case 0x6d:
                allowed = s->write_enabled && (value == 0x02 || value == 0xff);
                break;
            case 0x6f:
                allowed = s->write_enabled && s->unlocked && (value & 0x80) && (value & 0x20);
                break;
            case 0x71:
                allowed = s->write_enabled && s->unlocked;
                break;
            case 0xf4:
                allowed = s->write_enabled && (value == 0x9f || value == 0x3b);
                break;
            case 0xf5:
                allowed = s->write_enabled && (value == 0x22 || value == 0x00 || value == 0x01);
                break;
            default:
                break;
        }
    } else if (s->cleaning_up && s->entered && s->write_enabled) {
        /* Allow JEDEC identity validation and re-protection during cleanup. */
        switch (reg) {
            case 0x60:
                allowed = value == 0x46 || value == 0x47 || value == 0x42 || value == 0x43 ||
                          status_control ||
                          value == 0x20 || value == 0x21 || value == 0x78 || value == 0x79 ||
                          value == 0x5a || value == 0x5b;
                break;
            case 0x61:
                allowed = value == 0x9f || value == 0x05 || value == 0x35 || value == 0x15 ||
                          value == 0x01 || value == 0x04 ||
                          value == 0x36 || value == 0x3d || value == 0xff;
                break;
            case 0x64:
            case 0x65:
            case 0x66:
                allowed = true;
                break;
            case 0x6d:
                allowed = value == 0xff;
                break;
            case 0xf4:
                allowed = value == 0x9f || value == 0x3b;
                break;
            case 0xf5:
                allowed = value == 0x22 || value == 0x00 || value == 0x01;
                break;
            default:
                break;
        }
    }

    if (!allowed)
        return fail(s, "Flash policy rejected register %02X = %02X.", reg, value);
    if (s->io.write(s->io.context, reg, value))
        return fail(s, "I2C write failed at control register %02X.", reg);
    return 0;
}

static int write_fifo_checked(RtkFlashSession *s, const uint8_t *data, size_t len) {
    if (!s->entered || s->cleaning_up || !s->write_enabled || !s->unlocked)
        return fail(s, "Flash policy rejected FIFO write outside unlocked session.");
    if (!data || len == 0 || len > RTK_FLASH_PAGE_SIZE || !s->io.write_bytes)
        return fail(s, "Invalid FIFO write parameters.");
    if (s->io.write_bytes(s->io.context, 0x70, data, len))
        return fail(s, "I2C FIFO write failed (%zu bytes).", len);
    return 0;
}

static int wait_bits_ex(RtkFlashSession *s, uint8_t reg, uint8_t mask,
                        uint8_t wanted, unsigned timeout, bool ignore_cancel, uint8_t *matched) {
    uint64_t start = s->io.now_ms(s->io.context);
    for (;;) {
        uint8_t v;
        if (ignore_cancel ? read_reg_nocancel(s, reg, &v) : read_reg(s, reg, &v))
            return -1;
        if (v == 0xff)
            return fail(s, "Register %02X returned FF; not a valid completion.", reg);
        if (reg == 0x6f && s->entered && !(v & 0x80))
            return fail(s, "ISP mode lost while waiting for the controller (6F=%02X).", v);
        if ((v & mask) == wanted) {
            if (matched) *matched = v;
            return 0;
        }
        if (s->io.now_ms(s->io.context) - start >= timeout)
            return fail(s, "Timeout: register %02X, mask %02X, wanted %02X, got %02X.",
                        reg, mask, wanted, v);
        s->io.sleep_ms(s->io.context, 5);
    }
}

static int wait_bits(RtkFlashSession *s, uint8_t reg, uint8_t mask,
                     uint8_t wanted, unsigned timeout) {
    return wait_bits_ex(s, reg, mask, wanted, timeout, s->cleaning_up, NULL);
}

/* Logical register 0x223B controls the G32X status-write / WP gate.
 * Accessed externally through Realtek indexed window F4/F5. */
static int set_wp_gate(RtkFlashSession *s, uint8_t val) {
    if (write_checked(s, 0xf4, 0x9f) || write_checked(s, 0xf5, 0x22) ||
        write_checked(s, 0xf4, 0x3b) || write_checked(s, 0xf5, val ? 0x01 : 0x00))
        return -1;
    return 0;
}

static int spi_read_sr(RtkFlashSession *s, uint8_t opcode, uint8_t *out) {
    if (write_checked(s, 0x60, 0x42) || write_checked(s, 0x61, opcode) ||
        write_checked(s, 0x60, 0x43) || wait_bits(s, 0x60, 0x01, 0x00, 1500))
        return -1;
    return s->cleaning_up ? read_reg_nocancel(s, 0x67, out) : read_reg(s, 0x67, out);
}

static int spi_wait_flash_ready(RtkFlashSession *s, unsigned timeout_ms) {
    uint64_t start = s->io.now_ms(s->io.context);
    for (;;) {
        uint8_t sr1 = 0xff;
        if (spi_read_sr(s, 0x05, &sr1)) return -1;
        if (sr1 == 0xff)
            return fail(s, "Status register returned FF while waiting for flash ready.");
        if ((sr1 & 0x01u) == 0) return 0;
        if (s->io.now_ms(s->io.context) - start >= timeout_ms)
            return fail(s, "Timeout waiting for flash WIP to clear (SR1=%02X).", sr1);
        s->io.sleep_ms(s->io.context, 5);
    }
}

/* A lost acknowledgement can leave either the controller or the NOR busy. */
static int wait_for_flash_idle(RtkFlashSession *s) {
    if (wait_bits(s, 0x60, 1, 0, 10000) || wait_bits(s, 0x6f, 0x20, 0, 5000)) return -1;
    return spi_wait_flash_ready(s, 10000);
}

static int write_protection_status(RtkFlashSession *s, uint8_t sr1, uint8_t sr2) {
    if (set_wp_gate(s, 1)) return -1;
    uint8_t ctrl = status_write_control(&s->chip);
    int rc = 0;
    if (write_checked(s, 0x60, ctrl) || write_checked(s, 0x61, 0x01) ||
        write_checked(s, 0x64, sr1) || (s->chip.has_sr2 && write_checked(s, 0x65, sr2)) ||
        write_checked(s, 0x60, (uint8_t)(ctrl | 0x01)) || wait_bits(s, 0x60, 0x01, 0x00, 3000) ||
        write_checked(s, 0x61, 0xff))
        rc = -1;
    int wp_rc = set_wp_gate(s, 0);
    if (rc || wp_rc) return -1;
    return spi_wait_flash_ready(s, 1000);
}

static int spi_simple_cmd(RtkFlashSession *s, uint8_t ctrl, uint8_t opcode) {
    return (write_checked(s, 0x60, ctrl) || write_checked(s, 0x61, opcode) ||
            write_checked(s, 0x60, (uint8_t)(ctrl | 0x01)) ||
            wait_bits(s, 0x60, 0x01, 0x00, 3000)) ? -1 : 0;
}

void rtk_flash_init(RtkFlashSession *s, RtkFlashIO io) {
    memset(s, 0, sizeof(*s));
    s->io = io;
}

void rtk_flash_allow_writes(RtkFlashSession *s, bool allow) {
    s->write_enabled = allow;
}

int rtk_flash_probe(RtkFlashSession *s, uint8_t *mode) {
    if (!mode) return fail(s, "Invalid probe output pointer.");
    uint8_t a, b, c;
    if (read_reg(s, 0x6f, &a) || read_reg(s, 0x6f, &b) || read_reg(s, 0x6f, &c))
        return -1;
    if (a == 0xff || a != b || b != c)
        return fail(s, "ISP register is invalid or unstable: %02X %02X %02X.", a, b, c);
    *mode = a;
    return 0;
}

int rtk_flash_enter(RtkFlashSession *s) {
    if (s->entered || s->entry_attempted || s->recover_attempted)
        return fail(s, "Session already used.");
    if (rtk_flash_probe(s, &s->initial_mode)) return -1;
    if (s->initial_mode & 0x80)
        return fail(s, "Display is already in ISP. Use recover first.");
    if (check_cancel(s)) return -1;
    s->entry_attempted = true;
    if (write_checked(s, 0x6f, 0x81) ||
        wait_bits_ex(s, 0x6f, 0x80, 0x80, 1500, false, &s->entered_mode))
        return -1;
    s->entered = true;
    return 0;
}

uint32_t rtk_flash_classify(const uint8_t id[3], RtkFlashChip *out) {
    RtkFlashChip chip;
    memset(&chip, 0, sizeof(chip));
    memcpy(chip.jedec, id, 3);
    if (id[0] == 0xc2 && id[1] == 0x20) {
        chip.kind = RTK_CHIP_MACRONIX;
        chip.family = "Macronix MX25 family";
        chip.ewsr_opcode = 0x06;
    } else if (id[0] == 0xef && id[1] == 0x40) {
        chip.kind = RTK_CHIP_WINBOND;
        chip.family = "Winbond W25Q .V family";
        chip.ewsr_opcode = 0x50;
    } else if (id[0] == 0xc8 && id[1] == 0x40) {
        chip.kind = RTK_CHIP_GIGADEVICE;
        chip.family = "GigaDevice GD25Q family";
        chip.ewsr_opcode = 0x50;
    }
    if (chip.kind != RTK_CHIP_UNKNOWN && id[2] >= 0x13 && id[2] <= 0x18)
        chip.capacity = UINT32_C(1) << id[2];
    if (out) *out = chip;
    return chip.capacity;
}

/* The marking is independent evidence supplied by the operator. RDID alone
 * does not distinguish either Macronix erase geometry or Winbond SR3. */
static const RtkFlashProfile profiles[] = {
    {"MX25L1605",  {0xc2, 0x20, 0x15}, RTK_FLASH_LARGE_SECTOR, 0x9c, false, false, RTK_SFDP_ABSENT},
    {"MX25L1605D", {0xc2, 0x20, 0x15}, RTK_FLASH_SECTOR_SIZE,  0xbc, false, false, RTK_SFDP_ABSENT},
    {"MX25L1606E", {0xc2, 0x20, 0x15}, RTK_FLASH_SECTOR_SIZE,  0xbc, false, false, RTK_SFDP_REQUIRED},
    {"MX25V16066", {0xc2, 0x20, 0x15}, RTK_FLASH_SECTOR_SIZE,  0xbc, false, false, RTK_SFDP_REQUIRED},
    {"MX25V1606F", {0xc2, 0x20, 0x15}, RTK_FLASH_SECTOR_SIZE,  0xbc, false, false, RTK_SFDP_REQUIRED},
    {"W25Q16DV",   {0xef, 0x40, 0x15}, RTK_FLASH_SECTOR_SIZE,  0xfc, true,  false, RTK_SFDP_OPTIONAL},
    {"W25Q16JV-IQ",{0xef, 0x40, 0x15}, RTK_FLASH_SECTOR_SIZE,  0xfc, true,  true,  RTK_SFDP_OPTIONAL},
    {"GD25Q16C",   {0xc8, 0x40, 0x15}, RTK_FLASH_SECTOR_SIZE,  0xfc, true,  false, RTK_SFDP_OPTIONAL},
};

const RtkFlashProfile *rtk_flash_profile(const char *model) {
    for (size_t i = 0; model && i < sizeof(profiles) / sizeof(profiles[0]); ++i)
        if (!strcmp(model, profiles[i].model)) return &profiles[i];
    return NULL;
}

int rtk_flash_select_profile(RtkFlashSession *s, const RtkFlashProfile *profile) {
    if (s->status_saved || s->write_enabled)
        return fail(s, "Cannot change the flash profile during a write session.");
    s->chip.profile = NULL;
    s->chip.has_sr2 = false;
    s->chip.has_sr3 = false;
    if (!profile || rtk_flash_profile(profile->model) != profile ||
        !s->chip.capacity || memcmp(profile->jedec, s->chip.jedec, 3) != 0)
        return fail(s, "The marked chip model does not match the detected JEDEC ID.");
    s->chip.profile = profile;
    s->chip.has_sr2 = profile->has_sr2;
    s->chip.has_sr3 = profile->has_sr3;
    return 0;
}

static bool macronix_table_matches(const RtkFlashProfile *marked, const RtkSfdpTable *table) {
    if (table->major_rev != 1 || table->raw_data_len < 12) return false;
    const uint8_t *data = table->raw_data;
    if ((data[8] & 0x01u) || data[2] != 0) return false; /* Individual locks or different Vcc. */
    bool software_reset = (data[4] & 0x08u) != 0;
    if (!strcmp(marked->model, "MX25L1606E")) return data[3] == 0x27 && !software_reset;
    if (!strcmp(marked->model, "MX25V16066")) return data[3] == 0x23 && software_reset;
    if (!strcmp(marked->model, "MX25V1606F")) return data[3] == 0x23 && !software_reset;
    return false;
}

/* A saved BFPT can establish the erase size even when the report predates
 * vendor-table capture. A live Macronix write additionally needs that table. */
RtkMarkingMatch rtk_flash_check_marking(const RtkFlashProfile *marked, const RtkSfdpInfo *sf,
                                        uint32_t capacity) {
    if (!marked || !sf) return RTK_MARKING_CONFLICT;
    if (!sf->supported) {
        if (marked->sfdp_mode == RTK_SFDP_REQUIRED || !rtk_sfdp_header_is_blank(sf->raw_header))
            return RTK_MARKING_CONFLICT;
        return RTK_MARKING_MATCH;
    }
    if (marked->sfdp_mode == RTK_SFDP_ABSENT || rtk_sfdp_uniform_erase20(sf, capacity) != marked->erase_size)
        return RTK_MARKING_CONFLICT;
    if (marked->jedec[0] != 0xc2) return RTK_MARKING_MATCH;

    /* DW1 bits 4:3 specify the nonvolatile status register and WREN. */
    if (sf->raw_bfpt_len < 4 || (sf->raw_bfpt[0] & 0x18u) || !sf->table_count ||
        sf->table_count > RTK_SFDP_MAX_TABLES || sf->table_count > sf->header_count)
        return RTK_MARKING_CONFLICT;
    bool found_vendor = false;
    for (size_t i = 1; i < sf->table_count; ++i) {
        const RtkSfdpTable *table = &sf->tables[i];
        if (table->id_msb != 0xff || table->id_lsb != 0xc2) continue;
        if (!macronix_table_matches(marked, table)) return RTK_MARKING_CONFLICT;
        found_vendor = true;
    }
    if (sf->table_count < sf->header_count) return RTK_MARKING_INCOMPLETE;
    return found_vendor ? RTK_MARKING_MATCH : RTK_MARKING_CONFLICT;
}

bool rtk_flash_marking_fits(const RtkFlashProfile *marked, const RtkSfdpInfo *sf, uint32_t capacity) {
    return rtk_flash_check_marking(marked, sf, capacity) == RTK_MARKING_MATCH;
}

/* The G32X capture and Macronix PM2728 / PM2936 agree on the operations
 * used by this profile. The label describes a write protocol, not a part marking.
 * Do not expose it as an override for chips with an ambiguous JEDEC ID. */
static const RtkFlashProfile g32x_macronix = {
    "Macronix 16 Mbit, G32X SFDP", {0xc2, 0x20, 0x15}, 4096u, 0xbc, false, false, RTK_SFDP_REQUIRED
};

static bool matches_g32x_macronix(const RtkFlashChip *chip, const RtkFlashProbeInfo *p) {
    static const uint8_t basic[] = {
        0xe5,0x20,0x81,0xff, 0xff,0xff,0xff,0x00, 0x00,0xff,0x00,0xff,
        0x08,0x3b,0x00,0xff, 0xee,0xff,0xff,0xff, 0xff,0xff,0x00,0xff,
        0xff,0xff,0x00,0xff, 0x0c,0x20,0x0f,0x52, 0x10,0xd8,0x00,0xff
    };
    static const uint8_t vendor[] = {
        0x00,0x36,0x00,0x23, 0xf4,0x4f,0xff,0xff, 0xfe,0xc7,0xff,0xff, 0xff,0xff,0xff,0xff
    };
    const RtkSfdpInfo *sf = &p->sfdp;
    if (memcmp(chip->jedec, g32x_macronix.jedec, 3) || chip->capacity != 0x200000u ||
        p->rems[0] != 0xc2 || p->rems[1] != 0x14 || p->res != 0x14 ||
        sf->major_rev != 1 || sf->minor_rev != 0 || sf->header_count != 2 ||
        sf->table_count != 2 || sf->bfpt_major != 1 || sf->bfpt_minor != 0 ||
        sf->bfpt_dwords != 9 || sf->raw_bfpt_len != sizeof(basic) ||
        memcmp(sf->raw_bfpt, basic, sizeof(basic)))
        return false;
    const RtkSfdpTable *t = &sf->tables[1];
    return t->id_msb == 0xff && t->id_lsb == 0xc2 && t->major_rev == 1 && t->minor_rev == 0 &&
           t->dwords == 4 && t->raw_data_len == sizeof(vendor) &&
           memcmp(t->raw_data, vendor, sizeof(vendor)) == 0;
}

int rtk_flash_resolve_profile(RtkFlashSession *s, const RtkFlashProbeInfo *probe,
                              const RtkFlashProfile *marked) {
    if (!s->entered || !probe || s->write_enabled || s->status_saved)
        return fail(s, "Cannot resolve a write profile in this session.");
    s->chip.profile = NULL;
    s->chip.has_sr2 = false;
    s->chip.has_sr3 = false;
    const RtkSfdpInfo *sf = &probe->sfdp;
    const char *capacity_error = rtk_sfdp_capacity_error(sf, s->chip.capacity);
    if (capacity_error) return fail(s, "%s", capacity_error);
    bool recognized = matches_g32x_macronix(&s->chip, probe);
    if (marked) {
        if (!rtk_flash_marking_fits(marked, sf, s->chip.capacity))
            return fail(s, "Marked profile conflicts with the live SFDP or its geometry is unverified.");
        return rtk_flash_select_profile(s, marked);
    }
    if (recognized && rtk_sfdp_uniform_erase20(sf, s->chip.capacity))
        s->chip.profile = &g32x_macronix;
    return 0;
}

static int read_id_once(RtkFlashSession *s, uint8_t id[3]) {
    if (write_checked(s, 0x60, 0x46) || write_checked(s, 0x61, 0x9f) ||
        write_checked(s, 0x60, 0x47) || wait_bits(s, 0x60, 0x01, 0x00, 1500))
        return -1;
    for (unsigned i = 0; i < 3; ++i)
        if (read_reg(s, (uint8_t)(0x67 + i), &id[i])) return -1;
    return 0;
}

int rtk_flash_identify(RtkFlashSession *s, RtkFlashChip *out) {
    if (s->write_enabled || s->status_saved) return fail(s, "Cannot reclassify an active write session.");
    if (!s->entered) return fail(s, "ISP entry has not been confirmed.");
    uint8_t id[3];
    if (read_id_once(s, id)) return -1;
    for (unsigned attempt = 0; attempt < 2; ++attempt) {
        uint8_t again[3];
        if (read_id_once(s, again)) return -1;
        if (memcmp(id, again, 3) != 0)
            return fail(s, "JEDEC ID changed between reads.");
    }
    if (id[0] == 0 || id[0] == 0xff || id[0] == 0x7f ||
        (id[0] == id[1] && id[1] == id[2]))
        return fail(s, "Invalid JEDEC ID: %02X %02X %02X.", id[0], id[1], id[2]);
    rtk_flash_classify(id, &s->chip);
    if (out) *out = s->chip;
    return 0;
}

int rtk_flash_read_status(RtkFlashSession *s, RtkFlashStatus *st) {
    if (!s->entered) return fail(s, "ISP entry has not been confirmed.");
    if (s->chip.kind == RTK_CHIP_UNKNOWN)
        return fail(s, "Flash chip must be identified before reading status.");
    if (!st) return fail(s, "Invalid status output pointer.");
    memset(st, 0, sizeof(*st));
    if (spi_read_sr(s, 0x05, &st->sr1)) return -1;
    if (st->sr1 == 0xff || (st->sr1 & 1)) return fail(s, "Invalid or busy flash status.");
    if (s->chip.has_sr2) {
        st->has_sr2 = true;
        if (spi_read_sr(s, 0x35, &st->sr2)) return -1;
        if (st->sr2 == 0xff) return fail(s, "Invalid SR2 response.");
    }
    if (s->chip.has_sr3) {
        st->has_sr3 = true;
        if (spi_read_sr(s, 0x15, &st->sr3)) return -1;
        if (st->sr3 == 0xff) return fail(s, "Invalid SR3 response.");
        st->wps_individual_locks = (st->sr3 & 0x04) != 0;
    }
    return 0;
}

/* Hardware-verified from G32X firmware (0x860769b6):
 * 0x60 = 0x5E / 0x5F issues an SPI read command with 3 address bytes
 * (0x64..0x66) and captures 3 returned bytes in 0x67..0x69. */
static int spi_read_3addr_3data(RtkFlashSession *s, uint8_t opcode,
                                uint32_t addr, uint8_t out[3]) {
    if (write_checked(s, 0x60, 0x5e) || write_checked(s, 0x61, opcode) ||
        write_checked(s, 0x64, (uint8_t)(addr >> 16)) ||
        write_checked(s, 0x65, (uint8_t)(addr >> 8)) ||
        write_checked(s, 0x66, (uint8_t)addr) ||
        write_checked(s, 0x60, 0x5f) ||
        wait_bits(s, 0x60, 0x01, 0x00, 1500))
        return -1;
    for (unsigned i = 0; i < 3; ++i)
        if (read_reg(s, (uint8_t)(0x67 + i), &out[i])) return -1;
    return 0;
}

/* JEDEC SFDP (0x5A) clocks 3 address bytes + 1 dummy byte + data bytes.
 * Using 0x5E/0x5F, register 0x67 absorbs the dummy byte and 0x68..0x69
 * return two SFDP bytes starting at addr. */
static int read_sfdp_pair(void *context, uint32_t address, uint8_t pair[2]) {
    uint8_t response[3];
    if (spi_read_3addr_3data(context, 0x5a, address, response)) return -1;
    memcpy(pair, response + 1, 2);
    return 0;
}

int rtk_flash_read_probe_info(RtkFlashSession *s, RtkFlashProbeInfo *out) {
    if (!s->entered) return fail(s, "ISP entry has not been confirmed.");
    if (s->chip.kind == RTK_CHIP_UNKNOWN)
        return fail(s, "Flash chip must be identified before probing.");
    if (!out) return fail(s, "Invalid probe output pointer.");
    memset(out, 0, sizeof(*out));

    uint8_t rx[3];
    if (spi_read_3addr_3data(s, 0x90, 0x000000, rx)) return -1;
    out->rems[0] = rx[0];
    out->rems[1] = rx[1];

    if (spi_read_3addr_3data(s, 0xab, 0x000000, rx)) return -1;
    out->res = rx[0];

    if (s->chip.kind == RTK_CHIP_MACRONIX) {
        if (spi_read_sr(s, 0x2b, &out->scur)) return -1;
        out->has_scur = true;
    }

    s->error[0] = 0;
    if (rtk_sfdp_read(read_sfdp_pair, s, &out->sfdp)) {
        if (!s->error[0]) return fail(s, "Invalid or unreadable SFDP table.");
        return -1;
    }
    return 0;
}

int rtk_flash_read_region(RtkFlashSession *s, uint32_t offset, uint32_t length,
                          size_t chunk, RtkFlashDataSink sink, void *context) {
    if (!s->entered) return fail(s, "ISP entry has not been confirmed.");
    if (!sink || chunk == 0 || chunk > RTK_FLASH_MAX_CHUNK || length == 0 ||
        offset >= RTK_FLASH_MAX_CAPACITY || length > RTK_FLASH_MAX_CAPACITY - offset)
        return fail(s, "Invalid flash read range or chunk size.");
    uint8_t control;
    if (read_reg(s, 0x6c, &control)) return -1;
    if (control == 0xff)
        return fail(s, "Control register 6C returned FF; refusing to modify.");
    uint8_t data[RTK_FLASH_MAX_CHUNK];
    for (uint32_t done = 0; done < length;) {
        uint32_t count = length - done;
        if (count > RTK_FLASH_SECTOR_SIZE) count = RTK_FLASH_SECTOR_SIZE;
        uint32_t p = (offset + done - 1u) & 0xffffffu;
        if (write_checked(s, 0x64, (uint8_t)(p >> 16)) ||
            write_checked(s, 0x65, (uint8_t)(p >> 8)) ||
            write_checked(s, 0x66, (uint8_t)p) ||
            write_checked(s, 0x6a, 0x03) ||
            write_checked(s, 0x6c, control & 0x3f))
            return -1;
        uint8_t dummy;
        if (read_reg(s, 0x70, &dummy)) return -1;
        for (uint32_t n = 0; n < count;) {
            size_t amount = rtk_fifo_chunk(count - n, chunk);
            if (read_bytes(s, 0x70, data, amount)) return -1;
            if (sink(context, offset + done + n, data, amount))
                return fail(s, "Read consumer failed at offset %06X.", offset + done + n);
            n += (uint32_t)amount;
        }
        done += count;
    }
    return 0;
}

static bool protection_matches(const RtkFlashSession *s, RtkFlashStatus st, uint8_t sr1, uint8_t sr2) {
    /* Check both CMP and the status-register lock (S8). Only CMP is cleared. */
    return ((st.sr1 ^ sr1) & s->chip.profile->sr1_mask) == 0 &&
           (!s->chip.has_sr2 || ((st.sr2 ^ sr2) & 0x41) == 0);
}

int rtk_flash_unprotect(RtkFlashSession *s) {
    if (!s->entered || !s->write_enabled || !s->chip.profile || s->protection_pending)
        return fail(s, "Unlock requires an identified chip with a confirmed part marking and write permission.");
    RtkFlashStatus st;
    if (wait_bits(s, 0x6f, 0x80, 0x80, 0) || rtk_flash_read_status(s, &st)) return -1;
    s->saved_status = st;
    s->status_saved = true;
    /* A NACK can follow a successful hardware operation. Arm cleanup first. */
    s->protection_pending = true;
    s->protection_restored = false;
    if (write_checked(s, 0x62, 0x06) || write_checked(s, 0x63, s->chip.ewsr_opcode) ||
        write_checked(s, 0x6a, 0x03) || write_checked(s, 0x6b, 0x0b) ||
        write_checked(s, 0x6d, 0x02)) return -1;

    uint8_t sr1 = (uint8_t)(st.sr1 & ~s->chip.profile->sr1_mask);
    uint8_t sr2 = (uint8_t)(st.sr2 & ~0x40);
    if (!st.wps_individual_locks && !protection_matches(s, st, sr1, sr2)) {
        if (write_protection_status(s, sr1, sr2) || rtk_flash_read_status(s, &st)) return -1;
        if (!protection_matches(s, st, sr1, sr2))
            return fail(s, "Flash protection remained active after status write.");
    }
    if (write_checked(s, 0x61, 0xff)) return -1;
    s->unlocked = true;
    return 0;
}

/* A common read with three address bytes and one result byte. Only the
 * documented single-region Winbond lock commands pass this path. */
static int block_lock_command(RtkFlashSession *s, uint32_t addr, uint8_t opcode, uint8_t *locked) {
    uint8_t ctrl = locked ? 0x5a : 0x78;
    if (write_checked(s, 0x60, ctrl) || write_checked(s, 0x61, opcode) ||
        write_checked(s, 0x64, (uint8_t)(addr >> 16)) ||
        write_checked(s, 0x65, (uint8_t)(addr >> 8)) ||
        write_checked(s, 0x66, (uint8_t)addr) ||
        write_checked(s, 0x60, (uint8_t)(ctrl | 1)) ||
        wait_bits(s, 0x60, 1, 0, 3000)) return -1;
    if (locked) {
        if (read_reg(s, 0x67, locked)) return -1;
        if (*locked > 1) return fail(s, "Invalid individual lock readback at %06X.", addr);
    }
    return write_checked(s, 0x61, 0xff);
}

static int restore_sector_lock(RtkFlashSession *s) {
    if (!s->sector_lock_pending) return 0;
    uint32_t addr = s->sector_lock_address;
    uint8_t locked;
    if (block_lock_command(s, addr, 0x36, NULL) ||
        block_lock_command(s, addr, 0x3d, &locked)) return -1;
    if (!locked) return fail(s, "Individual lock was not restored at %06X.", addr);
    s->sector_lock_pending = false;
    return 0;
}

static int unlock_winbond_sector(RtkFlashSession *s, uint32_t addr) {
    uint8_t locked;
    if (restore_sector_lock(s) || block_lock_command(s, addr, 0x3d, &locked)) return -1;
    if (!locked) return 0;
    s->sector_lock_address = addr;
    s->sector_lock_pending = true;
    if (block_lock_command(s, addr, 0x39, NULL) ||
        block_lock_command(s, addr, 0x3d, &locked)) return -1;
    return locked ? fail(s, "Individual lock remained active at %06X.", addr) : 0;
}

int rtk_flash_protect(RtkFlashSession *s) {
    if (!s->protection_pending) return 0;
    /* The page engine may have reported mode loss before its first launch. */
    if (wait_bits_ex(s, 0x6f, 0x80, 0x80, 0, true, NULL)) return -1;
    bool prev_atomic = s->in_atomic_op;
    s->in_atomic_op = true;
    RtkFlashStatus actual;
    RtkFlashStatus saved = s->saved_status;
    /* The WP gate may have moved even if its last transfer returned an error. */
    int rc = set_wp_gate(s, 0);
    if (wait_for_flash_idle(s)) {
        s->in_atomic_op = prev_atomic;
        return -1;
    }
    if (restore_sector_lock(s)) rc = -1;
    if (rtk_flash_read_status(s, &actual)) rc = -1;
    else if (!saved.wps_individual_locks && !protection_matches(s, actual, saved.sr1, saved.sr2)) {
        if (write_protection_status(s, saved.sr1, saved.sr2)) rc = -1;
    }
    if (spi_simple_cmd(s, 0x20, 0x04)) rc = -1;
    if (write_checked(s, 0x6d, 0xff) || write_checked(s, 0x61, 0xff)) rc = -1;
    if (rtk_flash_read_status(s, &actual)) rc = -1;
    else if (!protection_matches(s, actual, saved.sr1, saved.sr2) ||
             actual.wps_individual_locks != saved.wps_individual_locks)
        rc = fail(s, "Protection readback differs from the saved status.");
    s->in_atomic_op = prev_atomic;
    if (!rc) {
        s->unlocked = false;
        s->protection_pending = false;
        s->protection_restored = true;
    }
    return rc;
}

static void mark_array_write(RtkFlashSession *s, uint32_t address) {
    uint32_t unit = address / s->chip.profile->erase_size;
    s->touched_units[unit / 8] |= (uint8_t)(1u << (unit % 8));
    s->image_unverified = true;
}

int rtk_flash_erase_sector(RtkFlashSession *s, uint32_t addr) {
    if (!s->entered || !s->write_enabled || !s->unlocked)
        return fail(s, "Flash must be unlocked before erasing a sector.");
    if (!s->chip.profile || (addr & (s->chip.profile->erase_size - 1u)) != 0 || addr >= s->chip.capacity)
        return fail(s, "Sector address %06X is unaligned or out of range.", addr);
    /* The controller may have left ISP since the previous unit. Check before
     * touching individual locks and again just before launching the erase. */
    if (wait_bits(s, 0x6f, 0x80, 0x80, 0)) return -1;

    if (s->chip.kind == RTK_CHIP_WINBOND && s->saved_status.wps_individual_locks) {
        if (unlock_winbond_sector(s, addr)) return -1;
    }
    /* Ignore cancellation once sector erase command is armed so erase completes cleanly. */
    bool prev_atomic = s->in_atomic_op;
    s->in_atomic_op = true;
    int rc = 0;
    if (write_checked(s, 0x64, (uint8_t)(addr >> 16)) ||
        write_checked(s, 0x65, (uint8_t)(addr >> 8)) ||
        write_checked(s, 0x66, (uint8_t)addr) ||
        write_checked(s, 0x60, 0xb8) ||
        write_checked(s, 0x61, 0x20) ||
        wait_bits(s, 0x6f, 0x80, 0x80, 0)) rc = -1;
    if (!rc) {
        mark_array_write(s, addr);
        if (write_checked(s, 0x60, 0xb9) ||
            wait_bits_ex(s, 0x60, 0x01, 0x00, 10000, true, NULL) ||
            wait_bits(s, 0x6f, 0x80, 0x80, 0) ||
            write_checked(s, 0x61, 0xff))
            rc = -1;
    }
    s->in_atomic_op = prev_atomic;
    return rc;
}

int rtk_flash_program_page(RtkFlashSession *s, uint32_t addr,
                           const uint8_t *data, size_t length,
                           size_t write_chunk) {
    if (!s->entered || !s->write_enabled || !s->unlocked || !s->chip.profile)
        return fail(s, "Flash must be unlocked before programming.");
    if (!data || length == 0 || write_chunk == 0 || write_chunk > RTK_FLASH_PAGE_SIZE ||
        addr >= s->chip.capacity || length > s->chip.capacity - addr)
        return fail(s, "Invalid flash program range or write chunk.");

    bool prev_atomic = s->in_atomic_op;
    s->in_atomic_op = true;
    int rc = 0;

    size_t done = 0;
    bool opcode_set = false;
    while (done < length) {
        uint32_t cur = addr + (uint32_t)done;
        size_t page_rem = RTK_FLASH_PAGE_SIZE - (cur & (RTK_FLASH_PAGE_SIZE - 1u));
        size_t n = length - done;
        if (n > write_chunk) n = write_chunk;
        if (n > page_rem) n = page_rem;

        /* Skip chunks consisting exclusively of 0xFF (erased NOR state). */
        bool all_ff = true;
        for (size_t i = 0; i < n; ++i) {
            if (data[done + i] != 0xff) { all_ff = false; break; }
        }
        if (all_ff) {
            done += n;
            continue;
        }

        /* RCDTool's direct ISP path stages the length and address before the
         * FIFO transfer. Finish the previous program before changing either. */
        uint8_t mode;
        if (wait_bits_ex(s, 0x6f, 0x20, 0x00, 5000, true, NULL) ||
            (!opcode_set && write_checked(s, 0x6d, 0x02)) ||
            write_checked(s, 0x71, (uint8_t)(n - 1u)) ||
            write_checked(s, 0x64, (uint8_t)(cur >> 16)) ||
            write_checked(s, 0x65, (uint8_t)(cur >> 8)) ||
            write_checked(s, 0x66, (uint8_t)cur) ||
            wait_bits_ex(s, 0x6f, 0x10, 0x10, 5000, true, NULL) ||
            write_fifo_checked(s, data + done, n) ||
            wait_bits_ex(s, 0x6f, 0x20, 0x00, 5000, true, &mode)) {
            rc = -1;
            break;
        }
        opcode_set = true;
        mark_array_write(s, cur);
        if (write_checked(s, 0x6f, (uint8_t)(mode | 0x20)) ||
            wait_bits_ex(s, 0x6f, 0x20, 0x00, 5000, true, NULL)) {
            rc = -1;
            break;
        }
        done += n;
    }
    s->in_atomic_op = prev_atomic;
    return rc;
}

int rtk_flash_apply_preserves(uint8_t *target_image, const uint8_t *current_image,
                              uint32_t capacity, const RtkFlashRange *ranges,
                              size_t range_count) {
    if (!target_image || !current_image || capacity == 0 ||
        (capacity & (RTK_FLASH_SECTOR_SIZE - 1u)) != 0)
        return -1;
    for (size_t i = 0; i < range_count; ++i) {
        uint32_t off = ranges[i].offset;
        uint32_t len = ranges[i].length;
        if (len == 0 || (off & (RTK_FLASH_SECTOR_SIZE - 1u)) != 0 ||
            (len & (RTK_FLASH_SECTOR_SIZE - 1u)) != 0 ||
            off >= capacity || len > capacity - off)
            return -1;
        memcpy(target_image + off, current_image + off, len);
    }
    return 0;
}

uint32_t rtk_flash_count_units(const uint8_t *current, const uint8_t *target,
                               uint32_t capacity, uint32_t unit) {
    if (!current || !target || !unit || capacity % unit) return 0;
    uint32_t changed = 0;
    for (uint32_t i = 0; i < capacity / unit; ++i)
        if (memcmp(current + i * unit, target + i * unit, unit)) ++changed;
    return changed;
}

uint32_t rtk_flash_count_changed_sectors(const uint8_t *current, const uint8_t *target,
                                         uint32_t capacity) {
    return rtk_flash_count_units(current, target, capacity, RTK_FLASH_SECTOR_SIZE);
}

typedef struct {
    const uint8_t *image;
    uint32_t next, end, mismatch;
} Verify;

static int verify_bytes(void *ctx, uint32_t offset, const uint8_t *data, size_t n) {
    Verify *v = ctx;
    if (offset != v->next || n > v->end - offset) return -1;
    if (memcmp(v->image + offset, data, n)) {
        size_t i = 0;
        while (v->image[offset + i] == data[i]) ++i;
        v->mismatch = offset + (uint32_t)i;
        return -1;
    }
    v->next += (uint32_t)n;
    return 0;
}

enum { READBACK_MISMATCH = -2 };

static int verify_range(RtkFlashSession *s, const uint8_t *image, uint32_t addr,
                        uint32_t len, size_t chunk) {
    Verify v = {image, addr, addr + len, UINT32_MAX};
    int rc = rtk_flash_read_region(s, addr, len, chunk, verify_bytes, &v);
    if (v.mismatch != UINT32_MAX) {
        fail(s, "Flash verification mismatch at 0x%06X.", v.mismatch);
        return READBACK_MISMATCH;
    }
    if (!rc && v.next != v.end) return fail(s, "Incomplete flash verification.");
    return rc;
}

int rtk_flash_verify_reference(RtkFlashSession *s, const uint8_t *image,
                               uint32_t capacity, size_t primary_chunk) {
    if (!image || capacity <= RTK_REFERENCE_PREFIX || capacity != s->chip.capacity ||
        !primary_chunk || primary_chunk > RTK_FLASH_MAX_CHUNK)
        return fail(s, "Invalid reference read parameters.");
    /* Change both the transfer width and the FIFO restart addresses. A block
     * transfer fault can otherwise cancel itself on write and readback. */
    size_t chunk = backup_reference_chunk(primary_chunk);
    if (verify_range(s, image, 0, RTK_REFERENCE_PREFIX, chunk) ||
        verify_range(s, image, RTK_REFERENCE_PREFIX, capacity - RTK_REFERENCE_PREFIX, chunk))
        return -1;
    return 0;
}

int rtk_flash_verify_image(RtkFlashSession *s, const uint8_t *image,
                           uint32_t capacity, size_t chunk) {
    if (!image || !capacity || capacity != s->chip.capacity)
        return fail(s, "Verification requires a full chip image.");
    if (verify_range(s, image, 0, capacity, chunk) ||
        rtk_flash_verify_reference(s, image, capacity, chunk)) return -1;
    s->image_unverified = false;
    return 0;
}

static int replace_unit(RtkFlashSession *s, const uint8_t *image, uint32_t addr,
                        size_t read_chunk, size_t write_chunk, RtkFlashStats *stats) {
    uint32_t unit = s->chip.profile->erase_size;
    if (rtk_flash_erase_sector(s, addr)) return -1;
    ++stats->sectors_erased;
    for (uint32_t po = 0; po < unit; po += RTK_FLASH_PAGE_SIZE) {
        const uint8_t *page = image + addr + po;
        size_t i = 0;
        while (i < RTK_FLASH_PAGE_SIZE && page[i] == 0xff) ++i;
        if (i == RTK_FLASH_PAGE_SIZE) { ++stats->pages_skipped_ff; continue; }
        if (rtk_flash_program_page(s, addr + po, page, RTK_FLASH_PAGE_SIZE, write_chunk)) return -1;
        ++stats->pages_programmed;
    }
    ++stats->sectors_programmed;
    int rc = verify_range(s, image, addr, unit, read_chunk);
    if (rc) return rc;
    if (restore_sector_lock(s)) return -1;
    ++stats->sectors_verified;
    return 0;
}

int rtk_flash_write_diff(RtkFlashSession *s, const uint8_t *current, const uint8_t *target,
                         uint32_t capacity, size_t read_chunk, size_t write_chunk, RtkFlashStats *stats,
                         RtkFlashProgress progress, void *progress_ctx) {
    if (!s->entered || !s->write_enabled || !s->unlocked || !s->chip.profile ||
        !current || !target || !capacity || capacity != s->chip.capacity ||
        !read_chunk || read_chunk > RTK_FLASH_MAX_CHUNK || !write_chunk || write_chunk > RTK_FLASH_PAGE_SIZE)
        return fail(s, "Invalid flash write session or parameters.");
    uint32_t unit = s->chip.profile->erase_size;
    RtkFlashStats local = {0};
    if (!stats) stats = &local;
    *stats = (RtkFlashStats){.sectors_total = capacity / unit,
        .sectors_changed = rtk_flash_count_units(current, target, capacity, unit)};
    for (uint32_t idx = 0; idx < stats->sectors_total; ++idx) {
        uint32_t off = idx * unit;
        if (!memcmp(current + off, target + off, unit)) continue;
        if (check_cancel(s)) return -1;
        bool atomic = s->in_atomic_op;
        s->in_atomic_op = true;
        int rc = replace_unit(s, target, off, read_chunk, write_chunk, stats);
        s->in_atomic_op = atomic;
        if (rc) return -1;
        if (progress) progress(progress_ctx, idx, stats->sectors_verified, stats->sectors_changed);
    }
    return rtk_flash_verify_image(s, target, capacity, read_chunk);
}

static int check_recovery_device(RtkFlashSession *s) {
    uint8_t mode, id[3];
    if (rtk_flash_probe(s, &mode)) return -1;
    if (!(mode & 0x80)) return fail(s, "ISP is unavailable for recovery.");
    if (wait_for_flash_idle(s) || read_id_once(s, id)) return -1;
    if (memcmp(id, s->chip.jedec, sizeof(id))) return fail(s, "Flash identity changed during recovery.");
    return 0;
}

int rtk_flash_rollback(RtkFlashSession *s, const uint8_t *original, uint32_t capacity,
                       size_t read_chunk, size_t write_chunk) {
    if (!s->image_unverified || !original || !s->chip.profile || !s->unlocked ||
        !capacity || capacity != s->chip.capacity || !read_chunk || read_chunk > RTK_FLASH_MAX_CHUNK ||
        !write_chunk || write_chunk > RTK_FLASH_PAGE_SIZE)
        return fail(s, "Invalid rollback session.");
    bool atomic = s->in_atomic_op;
    s->in_atomic_op = true;
    int rc = check_recovery_device(s);
    s->rollback_mismatched_units = 0;
    uint32_t unit = s->chip.profile->erase_size;
    RtkFlashStats stats = {0};
    for (uint32_t i = 0; !rc && i < capacity / unit; ++i) {
        if (!(s->touched_units[i / 8] & (1u << (i % 8)))) continue;
        rc = replace_unit(s, original, i * unit, read_chunk, write_chunk, &stats);
        if (rc == READBACK_MISMATCH) {
            if (s->rollback_mismatched_units++ == 0) s->rollback_first_mismatch_unit = i * unit;
            /* A completed data read exposed a local mismatch. Re-establish
             * identity, idle engines and protection before touching another unit. */
            rc = check_recovery_device(s);
            if (!rc) rc = restore_sector_lock(s);
        }
    }
    if (!rc && s->rollback_mismatched_units)
        rc = fail(s, "Rollback verification mismatch in %u erase unit(s), first at 0x%06X.",
                  s->rollback_mismatched_units, s->rollback_first_mismatch_unit);
    if (!rc) rc = rtk_flash_verify_image(s, original, capacity, read_chunk);
    s->in_atomic_op = atomic;
    return rc;
}

static int reset_and_check(RtkFlashSession *s) {
    uint8_t ee = 0;
    if (s->io.read(s->io.context, 0xee, &ee, 1) || ee == 0xff) ee = 0;
    s->reset_attempted = true;
    int write_result = write_checked(s, 0xee, (uint8_t)(ee | 2));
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
                retry_reset_needed = false;
                uint8_t retry_ee = 0;
                if (s->io.read(s->io.context, 0xee, &retry_ee, 1) || retry_ee == 0xff)
                    retry_ee = 0;
                write_result = write_checked(s, 0xee, (uint8_t)(retry_ee | 2));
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

int rtk_flash_finish(RtkFlashSession *s) {
    if (!s->entry_attempted || (s->reset_confirmed && !s->protection_pending)) return 0;
    char original[sizeof(s->error)];
    memcpy(original, s->error, sizeof(original));
    s->cleaning_up = true;
    int protect_rc = 0;
    if (s->protection_pending) {
        /* A failed rollback may have lost the controller or seen another chip.
         * Check the original device before replaying its protection settings. */
        if ((s->image_unverified && check_recovery_device(s)) || rtk_flash_protect(s)) {
            protect_rc = -1;
            snprintf(s->cleanup_error, sizeof(s->cleanup_error), "Protect failed: %s", s->error);
        }
    }
    int reset_rc = 0;
    if (s->image_unverified) {
        if (!protect_rc) snprintf(s->cleanup_error, sizeof(s->cleanup_error),
                                  "Image unverified; controller held in ISP. Keep power connected.");
        reset_rc = -1;
    } else if (!protect_rc && !s->reset_confirmed) {
        reset_rc = reset_and_check(s);
        if (reset_rc)
            snprintf(s->cleanup_error, sizeof(s->cleanup_error), "%s", s->error);
    }
    s->cleaning_up = false;
    memcpy(s->error, original, sizeof(original));
    return (protect_rc || reset_rc) ? -1 : 0;
}

int rtk_flash_recover(RtkFlashSession *s) {
    if (s->entered || s->entry_attempted || s->recover_attempted)
        return fail(s, "Session already used.");
    uint8_t mode;
    if (rtk_flash_probe(s, &mode)) return -1;
    if (!(mode & 0x80)) return fail(s, "Display is not in ISP; no reset was sent.");
    s->initial_mode = mode;
    s->recover_attempted = true;
    s->cleaning_up = true;
    int result = reset_and_check(s);
    s->cleaning_up = false;
    return result;
}
