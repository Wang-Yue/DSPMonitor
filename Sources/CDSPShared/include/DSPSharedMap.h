// Mapping the shared block (see DSPSharedState.h) and its guarded text.

#ifndef DSP_SHARED_MAP_H
#define DSP_SHARED_MAP_H

#include <stddef.h>
#include <stdint.h>

#include "DSPSharedState.h"

#ifdef __cplusplus
extern "C" {
#endif

size_t dspm_shared_size(void);

/// The longest instance name, without the terminating NUL.
#define DSPM_INSTANCE_MAX 64

/// Write instance `instance`'s block name into `name` (see
/// DSPM_SHARED_NAME_*): one engine per instance, each with its own block.
/// On Windows the instance is a playback device's endpoint GUID, on Linux
/// a name the user picks for one daemon. NULL or "" is the default block.
/// Returns 0 if the instance name is unusable: 1 to DSPM_INSTANCE_MAX
/// letters, digits and ".-_{}", not starting with '.'.
int dspm_block_name(const char *instance, char *name, size_t length);

/// Whether `instance` is a usable instance name (see dspm_block_name).
int dspm_valid_instance(const char *instance);

/// Map the block. The engine passes `create`: the block is created if it is
/// missing and started over if it has another layout (`*fresh` is then 1).
/// An app opens an existing block only. Returns NULL with a reason in
/// `error` on failure. `name` is the block's name (see dspm_block_name; in
/// UTF-8), or any shm_open name for tests. NULL maps the default block.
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

/// Append a log line (cut to DSPM_LOG_BYTES - 1 bytes), overwriting the
/// oldest. Safe from several threads, but not from the audio thread.
void dspm_log_append(dspm_shared *s, uint32_t level, uint64_t time_ms, const char *text);
/// Read log line `index` into `out` (a buffer of DSPM_LOG_BYTES), with its
/// level and time. Returns 1 if it was read, 0 if it is not written yet,
/// and -1 if it has been overwritten.
int dspm_log_read(const dspm_shared *s, uint32_t index, uint32_t *level, uint64_t *time_ms, char *out);

#ifdef __cplusplus
}
#endif

#endif
