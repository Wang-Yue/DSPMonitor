#pragma once

#include <pipewire/pipewire.h>
#include <spa/param/audio/format-utils.h>
#include <spa/param/props.h>
#include <spa/pod/builder.h>
#include <spa/utils/dict.h>
#include <stdint.h>
#include <string.h>

static inline void dsp_pw_init(void) {
  pw_init(NULL, NULL);
}

static inline const struct spa_pod *dsp_pw_build_f32_format(
    uint8_t *buf, uint32_t buf_size, uint32_t rate, uint32_t channels) {
  struct spa_pod_builder b = SPA_POD_BUILDER_INIT(buf, buf_size);
  struct spa_audio_info_raw info;
  memset(&info, 0, sizeof(info));
  info.format = SPA_AUDIO_FORMAT_F32;
  info.rate = rate;
  info.channels = channels;
  return spa_format_audio_raw_build(&b, SPA_PARAM_EnumFormat, &info);
}

static inline int dsp_pw_parse_raw_format(
    const struct spa_pod *param, struct spa_audio_info_raw *info) {
  if (!param || !info) return -1;
  memset(info, 0, sizeof(*info));
  return spa_format_audio_raw_parse(param, info);
}

static inline void dsp_pw_stream_events_init(
    struct pw_stream_events *events,
    void (*state_changed)(void *data, enum pw_stream_state old, enum pw_stream_state state, const char *error),
    void (*param_changed)(void *data, uint32_t id, const struct spa_pod *param),
    void (*process)(void *data)) {
  memset(events, 0, sizeof(*events));
  events->version = PW_VERSION_STREAM_EVENTS;
  events->state_changed = state_changed;
  events->param_changed = param_changed;
  events->process = process;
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

static inline void dsp_pw_core_events_init(
    struct pw_core_events *events,
    void (*done)(void *data, uint32_t id, int seq)) {
  memset(events, 0, sizeof(*events));
  events->version = PW_VERSION_CORE_EVENTS;
  events->done = done;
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

static inline struct pw_node *dsp_pw_registry_bind_node(
    struct pw_registry *registry, uint32_t id, uint32_t version) {
  return (struct pw_node *)pw_registry_bind(
      registry, id, PW_TYPE_INTERFACE_Node, version, 0);
}

static inline void dsp_pw_proxy_destroy(void *proxy) {
  pw_proxy_destroy((struct pw_proxy *)proxy);
}

static inline int dsp_pw_node_enum_params(
    struct pw_node *node, int seq, uint32_t id, uint32_t start, uint32_t num) {
  return pw_node_enum_params(node, seq, id, start, num, NULL);
}

static inline int dsp_pw_core_sync(struct pw_core *core, int seq) {
  return pw_core_sync(core, PW_ID_CORE, seq);
}

static inline struct pw_properties *dsp_pw_properties_new_empty(void) {
  return pw_properties_new(NULL, NULL);
}

static inline int dsp_pw_stream_connect(
    struct pw_stream *stream,
    int is_output,
    uint32_t flags,
    const struct spa_pod *param) {
  const struct spa_pod *params[1] = { param };
  return pw_stream_connect(
      stream,
      is_output ? PW_DIRECTION_OUTPUT : PW_DIRECTION_INPUT,
      PW_ID_ANY,
      (enum pw_stream_flags)flags,
      params,
      param ? 1 : 0);
}
