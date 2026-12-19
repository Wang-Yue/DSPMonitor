// Mapping the shared block: POSIX shared memory on Linux and macOS, a named
// file mapping on Windows. Shared with the GUI, which compiles this file too.

#include "DSPSharedState.h"

#include <stdio.h>
#include <string.h>

#ifdef _WIN32
#include <windows.h>
#include <sddl.h>
#else
#include <errno.h>
#include <fcntl.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <unistd.h>
#endif

#include "DSPSharedMap.h"

// MARK: Names

int dspm_valid_instance(const char *instance) {
  if (!instance || !*instance || instance[0] == '.') return 0;
  size_t length = 0;
  for (const char *c = instance; *c; c++, length++) {
    if (length >= DSPM_INSTANCE_MAX) return 0;
    char ch = *c;
    int ok = (ch >= 'a' && ch <= 'z') || (ch >= 'A' && ch <= 'Z') || (ch >= '0' && ch <= '9') ||
             ch == '.' || ch == '-' || ch == '_' || ch == '{' || ch == '}';
    if (!ok) return 0;
  }
  return 1;
}

int dspm_block_name(const char *instance, char *name, size_t length) {
  int written;
  int named = instance && *instance;
  if (named && !dspm_valid_instance(instance)) return 0;
#ifdef _WIN32
  written = named ? snprintf(name, length, "%s%s", DSPM_SHARED_NAME_WINDOWS_DEVICE_PREFIX, instance)
                  : snprintf(name, length, "%s", DSPM_SHARED_NAME_WINDOWS);
#else
  written = named ? snprintf(name, length, "%s%u-%s", DSPM_SHARED_NAME_PREFIX, (unsigned)getuid(), instance)
                  : snprintf(name, length, "%s%u", DSPM_SHARED_NAME_PREFIX, (unsigned)getuid());
#endif
  return written > 0 && (size_t)written < length;
}

static void set_error(char *error, size_t length, const char *what, long code) {
  if (error && length > 0) snprintf(error, length, "%s (error %ld)", what, code);
}

static int has_layout(const dspm_shared *s) {
  return s->magic == DSPM_SHARED_MAGIC && s->version == DSPM_SHARED_VERSION &&
         s->size == (uint32_t)sizeof(dspm_shared);
}

/// Start the block over: zeroed, unity faders, the identity written last.
static void initialize(dspm_shared *s) {
  memset(s, 0, sizeof(*s));
  for (int i = 0; i < DSPM_FADER_COUNT; i++) s->faders[i].volume_bits = dspm_float_to_bits(0.0f);
  s->version = DSPM_SHARED_VERSION;
  s->size = (uint32_t)sizeof(dspm_shared);
  dspm_fence();
  dspm_store32(&s->magic, DSPM_SHARED_MAGIC);
}

size_t dspm_shared_size(void) { return sizeof(dspm_shared); }

#ifdef _WIN32

// A named mapping loses its name when its last handle closes, even while
// views remain, so each view keeps its handle until it is unmapped.
// One view per device the APO runs on, plus the app's.
#define MAX_VIEWS 64
static struct {
  dspm_shared *view;
  HANDLE mapping;
} views[MAX_VIEWS];
static SRWLOCK views_lock = SRWLOCK_INIT;

static int keep_handle(dspm_shared *view, HANDLE mapping) {
  AcquireSRWLockExclusive(&views_lock);
  for (int i = 0; i < MAX_VIEWS; i++) {
    if (!views[i].view) {
      views[i].view = view;
      views[i].mapping = mapping;
      ReleaseSRWLockExclusive(&views_lock);
      return 1;
    }
  }
  ReleaseSRWLockExclusive(&views_lock);
  return 0;
}

dspm_shared *dspm_map(const char *name, int create, int *fresh, char *error, size_t error_length) {
  if (fresh) *fresh = 0;
  WCHAR wide[256];
  if (!MultiByteToWideChar(CP_UTF8, 0, name ? name : DSPM_SHARED_NAME_WINDOWS, -1, wide, 256)) {
    set_error(error, error_length, "Unusable shared block name", (long)GetLastError());
    return NULL;
  }
  HANDLE mapping = NULL;
  if (create) {
    // The audio engine's accounts and administrators get full access, and
    // interactive users may read and write (the GUI runs as one).
    PSECURITY_DESCRIPTOR descriptor = NULL;
    if (!ConvertStringSecurityDescriptorToSecurityDescriptorW(
            L"D:P(A;;GA;;;SY)(A;;GA;;;LS)(A;;GA;;;BA)(A;;GRGW;;;IU)", SDDL_REVISION_1, &descriptor,
            NULL)) {
      set_error(error, error_length, "Cannot build the security descriptor", (long)GetLastError());
      return NULL;
    }
    SECURITY_ATTRIBUTES attributes = {sizeof(attributes), descriptor, FALSE};
    mapping = CreateFileMappingW(INVALID_HANDLE_VALUE, &attributes, PAGE_READWRITE, 0,
                                 (DWORD)sizeof(dspm_shared), wide);
    DWORD code = GetLastError();
    LocalFree(descriptor);
    if (!mapping) {
      set_error(error, error_length, "Cannot create the shared block", (long)code);
      return NULL;
    }
  } else {
    mapping = OpenFileMappingW(FILE_MAP_READ | FILE_MAP_WRITE, FALSE, wide);
    if (!mapping) {
      set_error(error, error_length, "Cannot open the shared block", (long)GetLastError());
      return NULL;
    }
  }
  dspm_shared *s =
      (dspm_shared *)MapViewOfFile(mapping, FILE_MAP_READ | FILE_MAP_WRITE, 0, 0, sizeof(dspm_shared));
  if (!s) {
    set_error(error, error_length, "Cannot map the shared block", (long)GetLastError());
    CloseHandle(mapping);
    return NULL;
  }
  if (!has_layout(s)) {
    if (!create) {
      UnmapViewOfFile(s);
      CloseHandle(mapping);
      set_error(error, error_length, "The shared block has another layout", 0);
      return NULL;
    }
    initialize(s);
    if (fresh) *fresh = 1;
  }
  if (!keep_handle(s, mapping)) {
    UnmapViewOfFile(s);
    CloseHandle(mapping);
    set_error(error, error_length, "Too many shared block views", 0);
    return NULL;
  }
  return s;
}

void dspm_unmap(dspm_shared *s) {
  if (!s) return;
  HANDLE mapping = NULL;
  AcquireSRWLockExclusive(&views_lock);
  for (int i = 0; i < MAX_VIEWS; i++) {
    if (views[i].view == s) {
      mapping = views[i].mapping;
      views[i].view = NULL;
      views[i].mapping = NULL;
      break;
    }
  }
  ReleaseSRWLockExclusive(&views_lock);
  UnmapViewOfFile(s);
  if (mapping) CloseHandle(mapping);
}

void dspm_remove(const char *name) { (void)name; }

#else

dspm_shared *dspm_map(const char *override_name, int create, int *fresh, char *error,
                      size_t error_length) {
  if (fresh) *fresh = 0;
  char name[128];
  if (override_name) {
    snprintf(name, sizeof(name), "%s", override_name);
  } else {
    dspm_block_name(NULL, name, sizeof(name));
  }
  int fd = shm_open(name, create ? (O_RDWR | O_CREAT) : O_RDWR, 0600);
  if (fd < 0) {
    set_error(error, error_length, create ? "Cannot create the shared block" : "Cannot open the shared block",
              (long)errno);
    return NULL;
  }
  struct stat info;
  if (fstat(fd, &info) != 0) {
    set_error(error, error_length, "Cannot read the shared block's size", (long)errno);
    close(fd);
    return NULL;
  }
  int resized = 0;
  // Some systems (macOS) round the size up to whole pages.
  if ((size_t)info.st_size < sizeof(dspm_shared)) {
    if (!create) {
      set_error(error, error_length, "The shared block has another layout", 0);
      close(fd);
      return NULL;
    }
    // A block of another size belongs to another version: start a new one.
    if (info.st_size != 0) {
      close(fd);
      shm_unlink(name);
      fd = shm_open(name, O_RDWR | O_CREAT, 0600);
      if (fd < 0) {
        set_error(error, error_length, "Cannot create the shared block", (long)errno);
        return NULL;
      }
    }
    if (ftruncate(fd, (off_t)sizeof(dspm_shared)) != 0) {
      set_error(error, error_length, "Cannot size the shared block", (long)errno);
      close(fd);
      return NULL;
    }
    resized = 1;
  }
  void *memory = mmap(NULL, sizeof(dspm_shared), PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
  int code = errno;
  close(fd);
  if (memory == MAP_FAILED) {
    set_error(error, error_length, "Cannot map the shared block", (long)code);
    return NULL;
  }
  dspm_shared *s = (dspm_shared *)memory;
  if (resized || !has_layout(s)) {
    if (!create) {
      munmap(memory, sizeof(dspm_shared));
      set_error(error, error_length, "The shared block has another layout", 0);
      return NULL;
    }
    initialize(s);
    if (fresh) *fresh = 1;
  }
  return s;
}

void dspm_unmap(dspm_shared *s) {
  if (s) munmap(s, sizeof(dspm_shared));
}

void dspm_remove(const char *name) { shm_unlink(name); }

#endif

// MARK: Text

void dspm_write_text(dspm_shared *s, int field, const char *text) {
  if (field < 0 || field >= DSPM_TEXT_COUNT || !text) return;
  uint32_t *seq_word = &s->text_seq[field];
  char *out = s->text[field];
  uint32_t seq = dspm_load32_relaxed(seq_word);
  dspm_store32(seq_word, seq + 1);
  dspm_fence();
  for (size_t i = 0; i < DSPM_TEXT_BYTES; i++) {
    char c = i + 1 < DSPM_TEXT_BYTES ? text[i] : 0;
    dspm_store8_relaxed(&out[i], c);
    if (!c) break;
  }
  dspm_fence();
  dspm_store32(seq_word, seq + 2);
}

int dspm_read_text(const dspm_shared *s, int field, char *out) {
  out[0] = 0;
  if (field < 0 || field >= DSPM_TEXT_COUNT) return 0;
  const uint32_t *seq_word = &s->text_seq[field];
  const char *in = s->text[field];
  for (int attempt = 0; attempt < 100; attempt++) {
    uint32_t before = dspm_load32(seq_word);
    if (before & 1) continue;
    for (size_t i = 0; i < DSPM_TEXT_BYTES; i++) {
      out[i] = dspm_load8_relaxed(&in[i]);
      if (!out[i]) break;
    }
    dspm_fence();
    if (dspm_load32(seq_word) == before) {
      out[DSPM_TEXT_BYTES - 1] = 0;
      return 1;
    }
  }
  out[0] = 0;
  return 0;
}

// MARK: Log

void dspm_log_append(dspm_shared *s, uint32_t level, uint64_t time_ms, const char *text) {
  if (!s || !text) return;
  // Claim the next line; two writers never get the same one.
  uint32_t index = dspm_add32(&s->log_count, 1) - 1;
  dspm_log_line *line = &s->log[index % DSPM_LOG_LINES];
  dspm_store32(&line->seq, index * 2 + 1);
  dspm_fence();
  dspm_store32_relaxed(&line->level, level);
  dspm_store32_relaxed((uint32_t *)&line->time_ms, (uint32_t)time_ms);
  dspm_store32_relaxed((uint32_t *)&line->time_ms + 1, (uint32_t)(time_ms >> 32));
  for (size_t i = 0; i < DSPM_LOG_BYTES; i++) {
    char c = i + 1 < DSPM_LOG_BYTES ? text[i] : 0;
    dspm_store8_relaxed(&line->text[i], c);
    if (!c) break;
  }
  dspm_fence();
  dspm_store32(&line->seq, index * 2 + 2);
}

int dspm_log_read(const dspm_shared *s, uint32_t index, uint32_t *level, uint64_t *time_ms, char *out) {
  out[0] = 0;
  const dspm_log_line *line = &s->log[index % DSPM_LOG_LINES];
  uint32_t before = dspm_load32(&line->seq);
  // Behind the stamp the line will have: not written (or still being
  // written); past it: a newer line took its place.
  int32_t distance = (int32_t)(before - (index * 2 + 2));
  if (distance < 0) return 0;
  if (distance > 0) return -1;
  uint32_t lv = dspm_load32_relaxed(&line->level);
  uint64_t lo = dspm_load32_relaxed((const uint32_t *)&line->time_ms);
  uint64_t hi = dspm_load32_relaxed((const uint32_t *)&line->time_ms + 1);
  for (size_t i = 0; i < DSPM_LOG_BYTES; i++) {
    out[i] = dspm_load8_relaxed(&line->text[i]);
    if (!out[i]) break;
  }
  out[DSPM_LOG_BYTES - 1] = 0;
  dspm_fence();
  if (dspm_load32(&line->seq) != before) {
    out[0] = 0;
    return -1;
  }
  if (level) *level = lv;
  if (time_ms) *time_ms = lo | (hi << 32);
  return 1;
}
