#ifndef G32X_RTK_FIFO_H
#define G32X_RTK_FIFO_H

#include <stddef.h>

/* Preserve a block transaction at the end of a full flash window. For
 * example, split a four-byte tail into 2+2 when the block limit is three. */
static inline size_t rtk_fifo_chunk(size_t remaining, size_t limit) {
    if (remaining <= limit) return remaining;
    if (limit > 2 && remaining == limit + 1) return limit - 1;
    return limit;
}

/* Shift the second pass's address windows by an even number of bytes so
 * two-byte transfers cover the first and last bytes of a single-byte backup. */
enum { RTK_REFERENCE_PREFIX = 2 };
static inline size_t backup_reference_chunk(size_t primary) { return primary == 1 ? 2 : 1; }

#endif
