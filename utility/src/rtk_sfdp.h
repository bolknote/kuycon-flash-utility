#ifndef G32X_RTK_SFDP_H
#define G32X_RTK_SFDP_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#define RTK_SFDP_MAX_TABLES 4u

typedef struct {
    uint8_t opcode;
    uint32_t size_bytes;
} RtkSfdpEraseType;

typedef struct {
    uint8_t id_lsb;
    uint8_t id_msb;
    uint8_t major_rev;
    uint8_t minor_rev;
    uint8_t dwords;
    uint32_t offset;
    uint8_t raw_header[8];
    uint8_t raw_data[64];
    size_t raw_data_len;
} RtkSfdpTable;

typedef struct {
    bool supported;
    uint8_t major_rev;
    uint8_t minor_rev;
    uint16_t header_count;
    uint8_t bfpt_major;
    uint8_t bfpt_minor;
    uint8_t bfpt_dwords;
    uint32_t bfpt_offset;
    uint32_t density_bytes;
    const char *density_error; /* Static diagnostic for a present but unusable DW2. */
    bool dword1_4k_uniform;
    uint8_t dword1_4k_opcode;
    RtkSfdpEraseType erase_types[4];
    size_t erase_type_count;
    bool erase_4k_20_confirmed;
    uint8_t raw_header[16];
    uint8_t raw_bfpt[64];
    size_t raw_bfpt_len;
    RtkSfdpTable tables[RTK_SFDP_MAX_TABLES];
    size_t table_count;
} RtkSfdpInfo;

typedef int (*RtkSfdpReadPair)(void *, uint32_t address, uint8_t pair[2]);

int rtk_sfdp_read(RtkSfdpReadPair, void *context, RtkSfdpInfo *out);
bool rtk_sfdp_header_is_blank(const uint8_t header[16]);
bool rtk_sfdp_parse_table_header(const uint8_t header[8], RtkSfdpTable *out);
int rtk_flash_parse_sfdp(const uint8_t header[16], const uint8_t *bfpt,
                         size_t length, RtkSfdpInfo *out);
uint32_t rtk_sfdp_uniform_erase20(const RtkSfdpInfo *, uint32_t capacity);
const char *rtk_sfdp_capacity_error(const RtkSfdpInfo *, uint32_t capacity);

#endif
