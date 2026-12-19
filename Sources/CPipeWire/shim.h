// Thin C wrappers over the PipeWire API for Swift.
//
// Most of libpipewire's object API is macros (`spa_interface_call`), and
// formats are built with SPA pod builders; neither imports into Swift.
// Every wrapper here is a one-liner around such a macro or builder. No
// state lives on this side: listeners, hooks and event tables are owned by
// the Swift code that registers them.

#pragma once

#include <pipewire/pipewire.h>
#include <pipewire/extensions/metadata.h>
#include <spa/debug/types.h>
#include <spa/param/audio/format-utils.h>
#include <spa/param/audio/type-info.h>
#include <spa/param/props.h>
#include <spa/pod/builder.h>
#include <spa/utils/dict.h>
#include <spa/utils/result.h>
#include <stdbool.h>
#include <stdint.h>
#include <string.h>

// MARK: - Formats

/// Planar 32-bit float with `channels` channels at `positions`, and no rate:
/// a stream connected with it runs at whatever rate its graph runs at.
static inline const struct spa_pod *dsp_pw_build_planar_format(
    uint8_t *buf, uint32_t buf_size, uint32_t channels, const uint32_t *positions) {
  struct spa_pod_builder b = SPA_POD_BUILDER_INIT(buf, buf_size);
  struct spa_audio_info_raw info;
  memset(&info, 0, sizeof(info));
  info.format = SPA_AUDIO_FORMAT_F32P;
  info.channels = channels;
  if (positions && channels <= SPA_AUDIO_MAX_CHANNELS) {
    memcpy(info.position, positions, channels * sizeof(uint32_t));
  } else {
    info.flags |= SPA_AUDIO_FLAG_UNPOSITIONED;
  }
  return spa_format_audio_raw_build(&b, SPA_PARAM_EnumFormat, &info);
}

/// Rate and channel count of a raw audio `Format` param. Returns 0 on
/// success, a negative errno if `param` is not raw audio.
static inline int dsp_pw_parse_rate_channels(
    const struct spa_pod *param, uint32_t *rate, uint32_t *channels) {
  if (!param) return -EINVAL;
  uint32_t media_type, media_subtype;
  if (spa_format_parse(param, &media_type, &media_subtype) < 0) return -EINVAL;
  if (media_type != SPA_MEDIA_TYPE_audio || media_subtype != SPA_MEDIA_SUBTYPE_raw)
    return -EINVAL;
  struct spa_audio_info_raw info;
  memset(&info, 0, sizeof(info));
  if (spa_format_audio_raw_parse(param, &info) < 0) return -EINVAL;
  *rate = info.rate;
  *channels = info.channels;
  return 0;
}

/// The volume a `Props` param sets: `volume` times the loudest of
/// `channelVolumes` (linear), and `mute`. Fields the param leaves out are
/// not touched; returns how many were found.
static inline int dsp_pw_parse_volume(
    const struct spa_pod *param, float *linear, bool *mute) {
  if (!param || !spa_pod_is_object(param)) return 0;
  const struct spa_pod_object *object = (const struct spa_pod_object *)param;
  const struct spa_pod_prop *prop;
  float master = 1.0f, loudest = -1.0f;
  int found = 0;
  SPA_POD_OBJECT_FOREACH(object, prop) {
    switch (prop->key) {
    case SPA_PROP_volume:
      if (spa_pod_get_float(&prop->value, &master) >= 0) found++;
      break;
    case SPA_PROP_mute:
      if (spa_pod_get_bool(&prop->value, mute) >= 0) found++;
      break;
    case SPA_PROP_channelVolumes: {
      float volumes[SPA_AUDIO_MAX_CHANNELS];
      uint32_t count = spa_pod_copy_array(
          &prop->value, SPA_TYPE_Float, volumes, SPA_AUDIO_MAX_CHANNELS);
      for (uint32_t i = 0; i < count; i++)
        if (volumes[i] > loudest) loudest = volumes[i];
      if (count > 0) found++;
      break;
    }
    default:
      break;
    }
  }
  if (loudest >= 0.0f) *linear = master * loudest;
  return found;
}

/// The channel position id of a short name such as "FL" or "AUX3", or
/// SPA_AUDIO_CHANNEL_UNKNOWN.
static inline uint32_t dsp_pw_channel_position(const char *name) {
  return spa_debug_type_find_type_short(spa_type_audio_channel, name);
}

// MARK: - Events

static inline void dsp_pw_core_events_init(
    struct pw_core_events *events,
    void (*done)(void *data, uint32_t id, int seq),
    void (*error)(void *data, uint32_t id, int seq, int res, const char *message)) {
  memset(events, 0, sizeof(*events));
  events->version = PW_VERSION_CORE_EVENTS;
  events->done = done;
  events->error = error;
}

static inline void dsp_pw_registry_events_init(
    struct pw_registry_events *events,
    void (*global)(void *data, uint32_t id, uint32_t permissions, const char *type,
                   uint32_t version, const struct spa_dict *props),
    void (*global_remove)(void *data, uint32_t id)) {
  memset(events, 0, sizeof(*events));
  events->version = PW_VERSION_REGISTRY_EVENTS;
  events->global = global;
  events->global_remove = global_remove;
}

static inline void dsp_pw_node_events_init(
    struct pw_node_events *events,
    void (*info)(void *data, const struct pw_node_info *info),
    void (*param)(void *data, int seq, uint32_t id, uint32_t index, uint32_t next,
                  const struct spa_pod *param)) {
  memset(events, 0, sizeof(*events));
  events->version = PW_VERSION_NODE_EVENTS;
  events->info = info;
  events->param = param;
}

static inline void dsp_pw_metadata_events_init(
    struct pw_metadata_events *events,
    int (*property)(void *data, uint32_t subject, const char *key, const char *type,
                    const char *value)) {
  memset(events, 0, sizeof(*events));
  events->version = PW_VERSION_METADATA_EVENTS;
  events->property = property;
}

static inline void dsp_pw_stream_events_init(
    struct pw_stream_events *events,
    void (*state_changed)(void *data, enum pw_stream_state old, enum pw_stream_state state,
                          const char *error),
    void (*param_changed)(void *data, uint32_t id, const struct spa_pod *param),
    void (*process)(void *data)) {
  memset(events, 0, sizeof(*events));
  events->version = PW_VERSION_STREAM_EVENTS;
  events->state_changed = state_changed;
  events->param_changed = param_changed;
  events->process = process;
}

// MARK: - Objects

static inline struct pw_properties *dsp_pw_properties_new_empty(void) {
  return pw_properties_new(NULL, NULL);
}

static inline void dsp_pw_core_add_listener(
    struct pw_core *core, struct spa_hook *hook, const struct pw_core_events *events,
    void *data) {
  pw_core_add_listener(core, hook, events, data);
}

static inline int dsp_pw_core_sync(struct pw_core *core, int seq) {
  return pw_core_sync(core, PW_ID_CORE, seq);
}

static inline struct pw_registry *dsp_pw_core_get_registry(struct pw_core *core) {
  return pw_core_get_registry(core, PW_VERSION_REGISTRY, 0);
}

static inline void dsp_pw_registry_add_listener(
    struct pw_registry *registry, struct spa_hook *hook,
    const struct pw_registry_events *events, void *data) {
  pw_registry_add_listener(registry, hook, events, data);
}

static inline struct pw_node *dsp_pw_registry_bind_node(
    struct pw_registry *registry, uint32_t id) {
  return (struct pw_node *)pw_registry_bind(
      registry, id, PW_TYPE_INTERFACE_Node, PW_VERSION_NODE, 0);
}

static inline struct pw_metadata *dsp_pw_registry_bind_metadata(
    struct pw_registry *registry, uint32_t id) {
  return (struct pw_metadata *)pw_registry_bind(
      registry, id, PW_TYPE_INTERFACE_Metadata, PW_VERSION_METADATA, 0);
}

/// Watch `node`'s info, and its current `Format` and `Props` whenever
/// they change.
static inline void dsp_pw_node_watch(
    struct pw_node *node, struct spa_hook *hook, const struct pw_node_events *events,
    void *data) {
  pw_node_add_listener(node, hook, events, data);
  uint32_t ids[2] = { SPA_PARAM_Format, SPA_PARAM_Props };
  pw_node_subscribe_params(node, ids, 2);
}

static inline void dsp_pw_metadata_add_listener(
    struct pw_metadata *metadata, struct spa_hook *hook,
    const struct pw_metadata_events *events, void *data) {
  pw_metadata_add_listener(metadata, hook, events, data);
}

static inline void dsp_pw_proxy_destroy(void *proxy) {
  pw_proxy_destroy((struct pw_proxy *)proxy);
}

static inline int dsp_pw_stream_connect(
    struct pw_stream *stream, int is_output, uint32_t flags, const struct spa_pod *format) {
  const struct spa_pod *params[1] = { format };
  return pw_stream_connect(
      stream, is_output ? PW_DIRECTION_OUTPUT : PW_DIRECTION_INPUT, PW_ID_ANY,
      (enum pw_stream_flags)flags, params, 1);
}

// MARK: - Buffers

/// Frames in data plane `index` of `buffer` (planar F32), or 0.
static inline uint32_t dsp_pw_buffer_frames(const struct spa_buffer *buffer, uint32_t index) {
  if (index >= buffer->n_datas) return 0;
  const struct spa_data *d = &buffer->datas[index];
  if (!d->data || !d->chunk) return 0;
  uint32_t offset = SPA_MIN(d->chunk->offset, d->maxsize);
  return SPA_MIN(d->chunk->size, d->maxsize - offset) / sizeof(float);
}

/// Samples of planar channel `index` of a capture buffer, or NULL.
static inline const float *dsp_pw_buffer_samples(const struct spa_buffer *buffer, uint32_t index) {
  if (index >= buffer->n_datas) return NULL;
  const struct spa_data *d = &buffer->datas[index];
  if (!d->data || !d->chunk) return NULL;
  uint32_t offset = SPA_MIN(d->chunk->offset, d->maxsize);
  return (const float *)SPA_PTROFF(d->data, offset, void);
}

/// Room, in frames, of planar channel `index` of a playback buffer.
static inline uint32_t dsp_pw_buffer_capacity(const struct spa_buffer *buffer, uint32_t index) {
  if (index >= buffer->n_datas || !buffer->datas[index].data) return 0;
  return buffer->datas[index].maxsize / sizeof(float);
}

static inline float *dsp_pw_buffer_output(struct spa_buffer *buffer, uint32_t index) {
  if (index >= buffer->n_datas) return NULL;
  return (float *)buffer->datas[index].data;
}

/// Mark `frames` frames of planar channel `index` as written.
static inline void dsp_pw_buffer_set_written(
    struct spa_buffer *buffer, uint32_t index, uint32_t frames) {
  if (index >= buffer->n_datas || !buffer->datas[index].chunk) return;
  struct spa_chunk *c = buffer->datas[index].chunk;
  c->offset = 0;
  c->stride = sizeof(float);
  c->size = frames * sizeof(float);
  c->flags = 0;
}
