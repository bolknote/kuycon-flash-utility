#include "rtk_sfdp.h"
#include <string.h>

static int read_range(RtkSfdpReadPair read_pair, void *context, uint32_t address,
                      uint8_t *out, size_t length) {
    if (address >= 0x1000000u || length > 0x1000000u - address) return -1;
    for (size_t i = 0; i < length; i += 2) {
        uint8_t pair[2];
        if (read_pair(context, address + (uint32_t)i, pair)) return -1;
        out[i] = pair[0];
        if (i + 1 < length) out[i + 1] = pair[1];
    }
    return 0;
}

bool rtk_sfdp_header_is_blank(const uint8_t header[16]) {
    if (!header || (header[0] != 0 && header[0] != 0xff)) return false;
    for (size_t i = 1; i < 16; ++i)
        if (header[i] != header[0]) return false;
    return true;
}

bool rtk_sfdp_parse_table_header(const uint8_t ph[8], RtkSfdpTable *t) {
    if (!ph || !t) return false;
    memset(t, 0, sizeof(*t));
    memcpy(t->raw_header, ph, sizeof(t->raw_header));
    t->id_lsb = ph[0];
    t->minor_rev = ph[1];
    t->major_rev = ph[2];
    t->dwords = ph[3];
    t->offset = (uint32_t)ph[4] | ((uint32_t)ph[5] << 8) | ((uint32_t)ph[6] << 16);
    t->id_msb = ph[7];
    return (size_t)t->dwords * 4u <= 0x1000000u - t->offset;
}

int rtk_flash_parse_sfdp(const uint8_t header[16], const uint8_t *bfpt,
                         size_t bfpt_len, RtkSfdpInfo *out) {
    if (!header || !out) return -1;
    memset(out, 0, sizeof(*out));
    memcpy(out->raw_header, header, sizeof(out->raw_header));
    if (header[0] != 'S' || header[1] != 'F' || header[2] != 'D' || header[3] != 'P')
        return rtk_sfdp_header_is_blank(header) ? 0 : -1;

    out->supported = true;
    out->minor_rev = header[4];
    out->major_rev = header[5];
    out->header_count = (uint16_t)(header[6] + 1u);
    if (!rtk_sfdp_parse_table_header(header + 8, &out->tables[0])) return -1;
    out->table_count = 1;
    if (header[8] == 0x00 && header[15] == 0xff) {
        out->bfpt_minor = out->tables[0].minor_rev;
        out->bfpt_major = out->tables[0].major_rev;
        out->bfpt_dwords = out->tables[0].dwords;
        out->bfpt_offset = out->tables[0].offset;
    }

    if (header[8] == 0x00 && header[15] == 0xff && bfpt && bfpt_len > 0) {
        size_t copy_len = bfpt_len > sizeof(out->raw_bfpt) ? sizeof(out->raw_bfpt) : bfpt_len;
        memcpy(out->raw_bfpt, bfpt, copy_len);
        out->raw_bfpt_len = copy_len;
        memcpy(out->tables[0].raw_data, bfpt, copy_len);
        out->tables[0].raw_data_len = copy_len;

        if (bfpt_len >= 4) {
            out->dword1_4k_uniform = (bfpt[0] & 0x03u) == 0x01u;
            out->dword1_4k_opcode = bfpt[1];
        }
        if (bfpt_len >= 8) {
            uint32_t dw2 = (uint32_t)bfpt[4] | ((uint32_t)bfpt[5] << 8) |
                           ((uint32_t)bfpt[6] << 16) | ((uint32_t)bfpt[7] << 24);
            if ((dw2 & 0x80000000u) == 0) {
                if ((dw2 & 7u) == 7u) out->density_bytes = (dw2 + 1u) / 8u;
                else out->density_error = "SFDP density is not a whole number of bytes.";
            } else {
                uint32_t exp = dw2 & 0x7fffffffu;
                /* JESD216 DW2 reserves the exponential encoding for N >= 32.
                 * N >= 35 would require at least 2^32 bytes in our byte count. */
                if (exp < 32) out->density_error = "SFDP density exponent N is below the JESD216 minimum of 32.";
                else if (exp > 34) out->density_error = "SFDP density exceeds the supported 32-bit byte count.";
                else out->density_bytes = UINT32_C(1) << (exp - 3u);
            }
        }
        if (bfpt_len >= 36) {
            bool has_4k_20 = false;
            bool conflict_20 = false;
            for (size_t i = 0; i < 4; ++i) {
                uint8_t size_exp = bfpt[28 + 2 * i];
                uint8_t opcode = bfpt[29 + 2 * i];
                if (size_exp > 0 && opcode != 0x00 && opcode != 0xff) {
                    if (size_exp < 32) {
                        uint32_t sz = UINT32_C(1) << size_exp;
                        out->erase_types[out->erase_type_count++] = (RtkSfdpEraseType){opcode, sz};
                        if (opcode == 0x20u) {
                            if (sz == 4096u) has_4k_20 = true;
                            else conflict_20 = true;
                        }
                    } else if (opcode == 0x20u) {
                        conflict_20 = true;
                    }
                }
            }
            if (out->density_bytes && out->major_rev == 1 && out->bfpt_major == 1 && out->bfpt_dwords >= 9 &&
                out->dword1_4k_uniform && out->dword1_4k_opcode == 0x20u &&
                has_4k_20 && !conflict_20)
                out->erase_4k_20_confirmed = true;
        }
    }
    return 0;
}

const char *rtk_sfdp_capacity_error(const RtkSfdpInfo *sf, uint32_t capacity) {
    if (!sf->supported) return NULL;
    if (sf->density_error) return sf->density_error;
    if (!sf->density_bytes) return "SFDP density is missing from the basic parameter table.";
    if (sf->density_bytes != capacity) return "SFDP density conflicts with JEDEC capacity.";
    return NULL;
}

int rtk_sfdp_read(RtkSfdpReadPair read_pair, void *context, RtkSfdpInfo *out) {
    if (!read_pair || !out) return -1;
    memset(out, 0, sizeof(*out));
    uint8_t sfdp_hdr[16];
    if (read_range(read_pair, context, 0x000000, sfdp_hdr, sizeof(sfdp_hdr))) return -1;
    if (rtk_flash_parse_sfdp(sfdp_hdr, NULL, 0, out)) return -1;
    if (!out->supported) return 0;

    size_t count = out->header_count;
    if (count > RTK_SFDP_MAX_TABLES) count = RTK_SFDP_MAX_TABLES;
    for (size_t i = 0; i < count; ++i) {
        RtkSfdpTable *t = &out->tables[i];
        if (i) {
            uint8_t ph[8];
            if (read_range(read_pair, context, (uint32_t)(8u + 8u*i), ph, sizeof(ph))) return -1;
            if (!rtk_sfdp_parse_table_header(ph, t)) return -1;
        }
        size_t length = (size_t)t->dwords * 4u;
        if (length > sizeof(t->raw_data)) length = sizeof(t->raw_data);
        uint8_t data[sizeof(t->raw_data)];
        if (length && read_range(read_pair, context, t->offset, data, length)) return -1;
        if (i == 0 && t->id_lsb == 0 && t->id_msb == 0xff) {
            if (rtk_flash_parse_sfdp(sfdp_hdr, data, length, out)) return -1;
        } else {
            memcpy(t->raw_data, data, length);
            t->raw_data_len = length;
        }
        out->table_count = i + 1;
    }
    return 0;
}

/* A type in the erase list alone does not establish uniform coverage. */
uint32_t rtk_sfdp_uniform_erase20(const RtkSfdpInfo *s, uint32_t capacity) {
    if (!s || !s->supported || !s->erase_4k_20_confirmed ||
        !capacity || s->density_bytes != capacity)
        return 0;
    return 4096u;
}
