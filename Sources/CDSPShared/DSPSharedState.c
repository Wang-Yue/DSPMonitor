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
#define MAX_VIEWS 8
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
  (void)name;
  if (fresh) *fresh = 0;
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
                                 (DWORD)sizeof(dspm_shared), DSPM_SHARED_NAME_WINDOWS);
    DWORD code = GetLastError();
    LocalFree(descriptor);
    if (!mapping) {
      set_error(error, error_length, "Cannot create the shared block", (long)code);
      return NULL;
    }
  } else {
    mapping = OpenFileMappingW(FILE_MAP_READ | FILE_MAP_WRITE, FALSE, DSPM_SHARED_NAME_WINDOWS);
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

static void shared_name(char *name, size_t length) {
  snprintf(name, length, "%s%u", DSPM_SHARED_NAME_PREFIX, (unsigned)getuid());
}

dspm_shared *dspm_map(const char *override_name, int create, int *fresh, char *error,
                      size_t error_length) {
  if (fresh) *fresh = 0;
  char name[64];
  if (override_name) {
    snprintf(name, sizeof(name), "%s", override_name);
  } else {
    shared_name(name, sizeof(name));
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

void dspm_write_text(dspm_shared *s, const char *device, const char *message) {
  uint32_t seq = dspm_load32_relaxed(&s->text_seq);
  dspm_store32(&s->text_seq, seq + 1);
  dspm_fence();
  if (device) {
    for (size_t i = 0; i < DSPM_DEVICE_BYTES; i++) {
      char c = i + 1 < DSPM_DEVICE_BYTES ? device[i] : 0;
      __atomic_store_n(&s->device_name[i], c, __ATOMIC_RELAXED);
      if (!c) break;
    }
  }
  if (message) {
    for (size_t i = 0; i < DSPM_TEXT_BYTES; i++) {
      char c = i + 1 < DSPM_TEXT_BYTES ? message[i] : 0;
      __atomic_store_n(&s->config_message[i], c, __ATOMIC_RELAXED);
      if (!c) break;
    }
  }
  dspm_fence();
  dspm_store32(&s->text_seq, seq + 2);
}

int dspm_read_text(const dspm_shared *s, char *device, char *message) {
  for (int attempt = 0; attempt < 100; attempt++) {
    uint32_t before = dspm_load32(&s->text_seq);
    if (before & 1) continue;
    for (size_t i = 0; i < DSPM_DEVICE_BYTES; i++)
      device[i] = __atomic_load_n(&s->device_name[i], __ATOMIC_RELAXED);
    for (size_t i = 0; i < DSPM_TEXT_BYTES; i++)
      message[i] = __atomic_load_n(&s->config_message[i], __ATOMIC_RELAXED);
    dspm_fence();
    if (dspm_load32(&s->text_seq) == before) {
      device[DSPM_DEVICE_BYTES - 1] = 0;
      message[DSPM_TEXT_BYTES - 1] = 0;
      return 1;
    }
  }
  return 0;
}
