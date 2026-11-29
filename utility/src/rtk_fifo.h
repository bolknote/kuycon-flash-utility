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

/* An even offset keeps the two-byte reference pass entirely block-based when
 * the primary pass reads single bytes, including at the end of the array. */
enum { RTK_REFERENCE_PREFIX = 2 };
static inline size_t backup_reference_chunk(size_t primary) {
    return primary == 1 ? 2 : 1;
}

/* Only the standalone reader offers a faster, lower-assurance capture. */
static inline size_t fast_dump_reference_chunk(size_t primary) {
    if (primary <= 3) return backup_reference_chunk(primary);
    if (primary > 64) return 64;
    return primary == 64 ? 48 : primary - 1;
}

#endif
