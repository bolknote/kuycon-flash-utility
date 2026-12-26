#ifndef G32X_RTK_FLASH_H
#define G32X_RTK_FLASH_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include "rtk_sfdp.h"

#define RTK_FLASH_ISP_ADDRESS 0x4a
#define RTK_FLASH_SECTOR_SIZE 4096u
#define RTK_FLASH_LARGE_SECTOR 65536u
#define RTK_FLASH_PAGE_SIZE 256u
#define RTK_FLASH_MAX_CHUNK 256u
#define RTK_FLASH_MAX_CAPACITY 0x1000000u

typedef enum {
    RTK_CHIP_UNKNOWN = 0,
    RTK_CHIP_MACRONIX,
    RTK_CHIP_WINBOND,
    RTK_CHIP_GIGADEVICE
} RtkChipKind;

typedef struct {
    void *context;
    int (*read)(void *, uint8_t reg, uint8_t *data, size_t length);
    int (*write)(void *, uint8_t reg, uint8_t value);
    int (*write_bytes)(void *, uint8_t reg, const uint8_t *data, size_t length);
    uint64_t (*now_ms)(void *);
    void (*sleep_ms)(void *, unsigned);
    bool (*cancelled)(void *);
} RtkFlashIO;

typedef enum {
    RTK_SFDP_OPTIONAL = 0,
    RTK_SFDP_ABSENT,
    RTK_SFDP_REQUIRED
} RtkSfdpMode;

typedef enum {
    RTK_MARKING_CONFLICT,
    RTK_MARKING_INCOMPLETE,
    RTK_MARKING_MATCH
} RtkMarkingMatch;

typedef struct {
    const char *model;
    uint8_t jedec[3];
    uint32_t erase_size;
    uint8_t sr1_mask;
    bool has_sr2, has_sr3;
    RtkSfdpMode sfdp_mode;
} RtkFlashProfile;

typedef struct {
    const RtkFlashProfile *profile;
    uint8_t jedec[3];
    uint32_t capacity;
    RtkChipKind kind;
    const char *family;
    uint8_t ewsr_opcode;
    bool has_sr2;
    bool has_sr3;
} RtkFlashChip;

typedef struct {
    uint8_t rems[2];
    uint8_t res;
    bool has_scur;
    uint8_t scur;
    RtkSfdpInfo sfdp;
} RtkFlashProbeInfo;

typedef struct {
    uint8_t sr1;
    uint8_t sr2;
    uint8_t sr3;
    bool has_sr2;
    bool has_sr3;
    bool wps_individual_locks;
} RtkFlashStatus;

typedef struct {
    uint32_t offset;
    uint32_t length;
} RtkFlashRange;

typedef struct {
    uint32_t sectors_total;
    uint32_t sectors_changed;
    uint32_t sectors_erased;
    uint32_t sectors_programmed;
    uint32_t sectors_verified;
    uint32_t pages_programmed;
    uint32_t pages_skipped_ff;
} RtkFlashStats;

typedef void (*RtkFlashProgress)(void *context, uint32_t sector_index,
                                 uint32_t changed_done, uint32_t changed_total);

typedef int (*RtkFlashDataSink)(void *, uint32_t offset, const uint8_t *, size_t);

typedef struct {
    RtkFlashIO io;
    bool entry_attempted;
    bool recover_attempted;
    bool entered;
    bool write_enabled;
    bool unlocked;
    bool reset_attempted;
    bool reset_confirmed;
    bool cleaning_up;
    bool in_atomic_op;
    uint8_t initial_mode;
    uint8_t entered_mode;
    RtkFlashChip chip;
    RtkFlashStatus saved_status;
    bool status_saved;
    bool protection_pending, protection_restored;
    bool sector_lock_pending, image_unverified;
    uint32_t rollback_mismatched_units, rollback_first_mismatch_unit;
    uint32_t sector_lock_address;
    uint8_t touched_units[RTK_FLASH_MAX_CAPACITY / RTK_FLASH_SECTOR_SIZE / 8u];
    char error[256];
    char cleanup_error[256];
} RtkFlashSession;

void rtk_flash_init(RtkFlashSession *, RtkFlashIO);
int rtk_flash_probe(RtkFlashSession *, uint8_t *mode);
int rtk_flash_enter(RtkFlashSession *);
int rtk_flash_identify(RtkFlashSession *, RtkFlashChip *);
const RtkFlashProfile *rtk_flash_profile(const char *model);
int rtk_flash_select_profile(RtkFlashSession *, const RtkFlashProfile *);
int rtk_flash_read_status(RtkFlashSession *, RtkFlashStatus *);
int rtk_flash_read_probe_info(RtkFlashSession *, RtkFlashProbeInfo *);
RtkMarkingMatch rtk_flash_check_marking(const RtkFlashProfile *, const RtkSfdpInfo *, uint32_t capacity);
bool rtk_flash_marking_fits(const RtkFlashProfile *, const RtkSfdpInfo *, uint32_t capacity);
int rtk_flash_resolve_profile(RtkFlashSession *, const RtkFlashProbeInfo *,
                              const RtkFlashProfile *marked);
int rtk_flash_read_region(RtkFlashSession *, uint32_t offset, uint32_t length,
                          size_t chunk, RtkFlashDataSink, void *);
/* Compare an existing full read against an independent pass, without
 * changing the session's authorization to restart the controller. */
int rtk_flash_verify_reference(RtkFlashSession *, const uint8_t *image,
                               uint32_t capacity, size_t primary_chunk);

/* Must be explicitly enabled before unlock/erase/program can pass policy gate. */
void rtk_flash_allow_writes(RtkFlashSession *, bool allow);
int rtk_flash_unprotect(RtkFlashSession *);
int rtk_flash_protect(RtkFlashSession *);
int rtk_flash_erase_sector(RtkFlashSession *, uint32_t addr);
int rtk_flash_program_page(RtkFlashSession *, uint32_t addr,
                           const uint8_t *data, size_t length,
                           size_t write_chunk);

/* Merge preserved ranges from current_image into target_image (in-place). */
int rtk_flash_apply_preserves(uint8_t *target_image, const uint8_t *current_image,
                              uint32_t capacity, const RtkFlashRange *ranges,
                              size_t range_count);

uint32_t rtk_flash_count_units(const uint8_t *, const uint8_t *, uint32_t capacity, uint32_t unit);
/* Count differing logical 4 KiB sectors for comparison and offline planning. */
uint32_t rtk_flash_count_changed_sectors(const uint8_t *current_image,
                                         const uint8_t *target_image,
                                         uint32_t capacity);

/* Update whole physical erase units and verify the entire target before reset. */
int rtk_flash_write_diff(RtkFlashSession *, const uint8_t *current_image,
                         const uint8_t *target_image, uint32_t capacity,
                         size_t read_chunk, size_t write_chunk,
                         RtkFlashStats *stats,
                         RtkFlashProgress progress, void *progress_ctx);

int rtk_flash_verify_image(RtkFlashSession *, const uint8_t *, uint32_t capacity, size_t chunk);
int rtk_flash_rollback(RtkFlashSession *, const uint8_t *original, uint32_t capacity,
                       size_t read_chunk, size_t write_chunk);

/* Restore protection. An unverified image or protection state inhibits restart. */
int rtk_flash_finish(RtkFlashSession *);
int rtk_flash_recover(RtkFlashSession *);
uint32_t rtk_flash_classify(const uint8_t jedec[3], RtkFlashChip *out);

#endif
