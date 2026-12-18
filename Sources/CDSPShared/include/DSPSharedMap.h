// Mapping the shared block (see DSPSharedState.h) and its guarded text.

#ifndef DSP_SHARED_MAP_H
#define DSP_SHARED_MAP_H

#include <stddef.h>

#include "DSPSharedState.h"

#ifdef __cplusplus
extern "C" {
#endif

size_t dspm_shared_size(void);

/// Map the block. The engine passes `create`: the block is created if it is
/// missing and started over if it has another layout (`*fresh` is then 1).
/// An app opens an existing block only. Returns NULL with a reason in
/// `error` on failure. `name` overrides the system name (POSIX only; for
/// tests), NULL for the real block.
dspm_shared *dspm_map(const char *name, int create, int *fresh, char *error, size_t error_length);
void dspm_unmap(dspm_shared *s);
/// Remove a block mapped by name (POSIX only; for tests).
void dspm_remove(const char *name);

/// Write text field `field` (DSPM_TEXT_*), cut to DSPM_TEXT_BYTES - 1
/// bytes. One writer per field at a time.
void dspm_write_text(dspm_shared *s, int field, const char *text);
/// Read text field `field` into `out`, a buffer of DSPM_TEXT_BYTES.
/// Returns 0 (and an empty string) if a writer kept it busy.
int dspm_read_text(const dspm_shared *s, int field, char *out);

#ifdef __cplusplus
}
#endif

#endif
