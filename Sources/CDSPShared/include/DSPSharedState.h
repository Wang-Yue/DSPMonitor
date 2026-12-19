// The block of shared memory through which a control app (the GUI) talks to
// a running engine (the Linux daemon or the Windows APO):
//
//   * faders: the app writes each fader's level and mute; the engine's audio
//     thread applies them every chunk, ramping as usual. While the main
//     fader follows the device's system volume (main_linked), the engine
//     also writes the main fader when the system volume moves, and the app
//     shows what it finds there.
//   * status: the engine publishes its state, format, device and whether
//     the last configuration file it read was applied.
//   * log: the engine's recent log lines, which the app shows with its own.
//   * telemetry: while an app is watching, the engine publishes per-channel
//     levels of the latest chunk and a history of recent samples on both
//     sides (before and after the pipeline).
//
// The configuration itself still travels through the configuration file,
// which the engine watches.
//
// The engine creates the block and owns its layout; the app only opens it.
// Every field is accessed atomically through the helpers below (floats as
// their bit patterns), so neither side ever blocks the other. Text fields
// are guarded by a sequence counter: the writer makes it odd while writing,
// and a reader retries if it saw an odd count or the count changed.
//
// This header is plain C so that Swift (through its clang importer) and the
// C++ app include the same definition.

#ifndef DSP_SHARED_STATE_H
#define DSP_SHARED_STATE_H

#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

#define DSPM_SHARED_MAGIC 0x4D505344u /* "DSPM" */
#define DSPM_SHARED_VERSION 2u

/// Channels per side the block carries; extra channels are not published.
#define DSPM_MAX_CHANNELS 16
#define DSPM_FADER_COUNT 5
/// Frames of history per channel (a power of two; about 0.68 s at 48 kHz).
#define DSPM_HISTORY_FRAMES 32768
/// The most frames published at once; longer writes are split.
#define DSPM_HISTORY_MAX_WRITE 4096
/// Bytes per text field, including the terminating NUL.
#define DSPM_TEXT_BYTES 4096
/// Log lines the block keeps (a power of two), and bytes per line
/// including the terminating NUL; longer lines are cut.
#define DSPM_LOG_LINES 256
#define DSPM_LOG_BYTES 512

/// Shared memory names, one block per engine instance (see dspm_block_name).
/// On Linux `/dspmonitor-<uid>` for the default daemon and
/// `/dspmonitor-<uid>-<instance>` for a named one (shm_open). On Windows a
/// named file mapping per playback device, `Global\DSPMonitor-{guid}` with
/// the device's endpoint GUID in lowercase, and `Global\DSPMonitor` for an
/// APO that could not tell which device it runs on.
#define DSPM_SHARED_NAME_PREFIX "/dspmonitor-"
#define DSPM_SHARED_NAME_WINDOWS "Global\\DSPMonitor"
#define DSPM_SHARED_NAME_WINDOWS_DEVICE_PREFIX "Global\\DSPMonitor-"

enum {
  DSPM_STATE_INACTIVE = 0,
  DSPM_STATE_STARTING = 1,
  DSPM_STATE_RUNNING = 2,
  DSPM_STATE_PAUSED = 3,
  DSPM_STATE_STALLED = 4,
};

enum {
  DSPM_CONFIG_NONE = 0,     /* no configuration read yet */
  DSPM_CONFIG_APPLIED = 1,  /* the file's configuration is running */
  DSPM_CONFIG_REJECTED = 2, /* the file was not applied; see config_message */
};

/// The block's text fields.
enum {
  /// The device the engine processes, as a person would name it.
  DSPM_TEXT_DEVICE = 0,
  /// What the last configuration load did: the error, or what it applied.
  DSPM_TEXT_MESSAGE = 1,
  /// The configuration file the engine reads.
  DSPM_TEXT_CONFIG_PATH = 2,
  /// The devices a configuration may name, one per line as
  /// `<description>\t<name>` (Linux; empty on Windows).
  DSPM_TEXT_DEVICES = 3,
  DSPM_TEXT_COUNT = 4
};

/// A log line's severity.
enum {
  DSPM_LOG_ERROR = 1,
  DSPM_LOG_WARN = 2,
  DSPM_LOG_INFO = 3,
  DSPM_LOG_DEBUG = 4,
  DSPM_LOG_TRACE = 5,
};

/// One log line. `seq` is 2 * index + 1 while line `index` is written into
/// it and 2 * index + 2 once it holds it (wrapping), so a reader can tell a
/// line it wants from one still being written or already overwritten.
typedef struct dspm_log_line {
  uint32_t seq;
  uint32_t level;     /* DSPM_LOG_* */
  uint64_t time_ms;   /* when it was logged, in ms since 1970 (UTC) */
  char text[DSPM_LOG_BYTES]; /* UTF-8, NUL-terminated: "label: message" */
} dspm_log_line;

typedef struct dspm_fader {
  uint32_t volume_bits; /* target level in dB, as float bits */
  uint32_t muted;
} dspm_fader;

typedef struct dspm_side {
  uint32_t channels; /* channels published (at most DSPM_MAX_CHANNELS) */
  uint32_t _pad;
  /// Total frames ever written to `history`; frame i lives at i % HISTORY.
  uint64_t write_index;
  uint32_t rms_bits[DSPM_MAX_CHANNELS];  /* linear, float bits */
  uint32_t peak_bits[DSPM_MAX_CHANNELS]; /* linear, float bits */
  uint32_t history[DSPM_MAX_CHANNELS][DSPM_HISTORY_FRAMES]; /* float bits */
} dspm_side;

typedef struct dspm_shared {
  // Identity: written once by the engine.
  uint32_t magic;
  uint32_t version;
  uint32_t size; /* sizeof(dspm_shared) */
  uint32_t engine_pid;

  // Engine to app.
  /// Bumped by the engine about every 250 ms while it runs.
  uint32_t engine_heartbeat;
  uint32_t state; /* DSPM_STATE_* */
  uint32_t sample_rate;
  uint32_t chunk_size;
  uint32_t channels;
  uint32_t config_status;     /* DSPM_CONFIG_* */
  uint32_t config_generation; /* bumped whenever config_status is written */
  /// 1 while the main fader follows the device's system volume: the system
  /// applies its level, and the engine writes faders[0] when it moves.
  uint32_t main_linked;
  /// One sequence lock per text field (see dspm_read_text).
  uint32_t text_seq[DSPM_TEXT_COUNT];
  /// UTF-8 text, NUL-terminated: DSPM_TEXT_*.
  char text[DSPM_TEXT_COUNT][DSPM_TEXT_BYTES];

  /// Log lines ever written (wrapping); line i lives at i % DSPM_LOG_LINES.
  uint32_t log_count;
  uint32_t _pad0;
  dspm_log_line log[DSPM_LOG_LINES];

  // App to engine.
  dspm_fader faders[DSPM_FADER_COUNT];
  /// Bumped by the app after it changes faders, so the engine saves them.
  uint32_t fader_generation;
  /// Bumped by the app at least every 500 ms while it shows telemetry.
  uint32_t viewer_heartbeat;

  // Telemetry, engine to app.
  /// Whether the engine is publishing (it is while a viewer is alive).
  uint32_t telemetry_active;
  uint32_t _pad1;
  dspm_side capture;  /* the signal entering the pipeline */
  dspm_side playback; /* the signal leaving it */
} dspm_shared;

// MARK: Atomic access

#if defined(__clang__) || defined(__GNUC__)

static inline uint32_t dspm_load32(const uint32_t *p) {
  return __atomic_load_n(p, __ATOMIC_ACQUIRE);
}
static inline void dspm_store32(uint32_t *p, uint32_t v) {
  __atomic_store_n(p, v, __ATOMIC_RELEASE);
}
static inline uint32_t dspm_load32_relaxed(const uint32_t *p) {
  return __atomic_load_n(p, __ATOMIC_RELAXED);
}
static inline void dspm_store32_relaxed(uint32_t *p, uint32_t v) {
  __atomic_store_n(p, v, __ATOMIC_RELAXED);
}
static inline uint32_t dspm_add32(uint32_t *p, uint32_t v) {
  return __atomic_add_fetch(p, v, __ATOMIC_ACQ_REL);
}
static inline uint64_t dspm_load64(const uint64_t *p) {
  return __atomic_load_n(p, __ATOMIC_ACQUIRE);
}
static inline void dspm_store64(uint64_t *p, uint64_t v) {
  __atomic_store_n(p, v, __ATOMIC_RELEASE);
}
static inline char dspm_load8_relaxed(const char *p) {
  return __atomic_load_n(p, __ATOMIC_RELAXED);
}
static inline void dspm_store8_relaxed(char *p, char v) {
  __atomic_store_n(p, v, __ATOMIC_RELAXED);
}
static inline void dspm_fence(void) { __atomic_thread_fence(__ATOMIC_SEQ_CST); }

#elif defined(_MSC_VER)

// MSVC (a control app built with it): aligned accesses through
// __iso_volatile_* are single-copy atomic and never get the /volatile:ms
// barriers, so the ordering is explicit. x64 orders loads and stores
// already (only the compiler needs holding back); ARM64 needs dmb.
#include <intrin.h>

#if defined(_M_ARM64) || defined(_M_ARM64EC)
#define DSPM_BARRIER() __dmb(_ARM64_BARRIER_ISH)
#define DSPM_FULL_FENCE() __dmb(_ARM64_BARRIER_ISH)
#elif defined(_M_X64)
#define DSPM_BARRIER() _ReadWriteBarrier()
#define DSPM_FULL_FENCE() _mm_mfence()
#else
#error "DSPSharedState.h supports x64 and ARM64 with MSVC"
#endif

static inline uint32_t dspm_load32(const uint32_t *p) {
  uint32_t v = (uint32_t)__iso_volatile_load32((const volatile __int32 *)p);
  DSPM_BARRIER();
  return v;
}
static inline void dspm_store32(uint32_t *p, uint32_t v) {
  DSPM_BARRIER();
  __iso_volatile_store32((volatile __int32 *)p, (__int32)v);
}
static inline uint32_t dspm_load32_relaxed(const uint32_t *p) {
  return (uint32_t)__iso_volatile_load32((const volatile __int32 *)p);
}
static inline void dspm_store32_relaxed(uint32_t *p, uint32_t v) {
  __iso_volatile_store32((volatile __int32 *)p, (__int32)v);
}
static inline uint32_t dspm_add32(uint32_t *p, uint32_t v) {
  return (uint32_t)_InterlockedExchangeAdd((volatile long *)p, (long)v) + v;
}
static inline uint64_t dspm_load64(const uint64_t *p) {
  uint64_t v = (uint64_t)__iso_volatile_load64((const volatile __int64 *)p);
  DSPM_BARRIER();
  return v;
}
static inline void dspm_store64(uint64_t *p, uint64_t v) {
  DSPM_BARRIER();
  __iso_volatile_store64((volatile __int64 *)p, (__int64)v);
}
static inline char dspm_load8_relaxed(const char *p) {
  return (char)__iso_volatile_load8((const volatile __int8 *)p);
}
static inline void dspm_store8_relaxed(char *p, char v) {
  __iso_volatile_store8((volatile __int8 *)p, (__int8)v);
}
static inline void dspm_fence(void) { DSPM_FULL_FENCE(); }

#else
#error "DSPSharedState.h needs clang, GCC or MSVC"
#endif

static inline float dspm_bits_to_float(uint32_t bits) {
  union {
    uint32_t u;
    float f;
  } v;
  v.u = bits;
  return v.f;
}
static inline uint32_t dspm_float_to_bits(float f) {
  union {
    uint32_t u;
    float f;
  } v;
  v.f = f;
  return v.u;
}

// Pointers into the block for Swift, which cannot take the address of a C
// struct member through an imported pointer without unsafe casts.
static inline uint32_t *dspm_fader_volume(dspm_shared *s, int i) { return &s->faders[i].volume_bits; }
static inline uint32_t *dspm_fader_muted(dspm_shared *s, int i) { return &s->faders[i].muted; }
static inline dspm_side *dspm_capture(dspm_shared *s) { return &s->capture; }
static inline dspm_side *dspm_playback(dspm_shared *s) { return &s->playback; }
static inline uint32_t *dspm_side_rms(dspm_side *d, int ch) { return &d->rms_bits[ch]; }
static inline uint32_t *dspm_side_peak(dspm_side *d, int ch) { return &d->peak_bits[ch]; }
static inline uint32_t *dspm_side_history(dspm_side *d, int ch) { return d->history[ch]; }

#ifdef __cplusplus
}
#endif

#endif
