#pragma once

#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

enum DSPMonitorAPOStatus {
    DSPMonitorAPOStatusSuccess = 0,
    DSPMonitorAPOStatusInvalidArgument = 1,
    DSPMonitorAPOStatusInvalidConfiguration = 2,
    DSPMonitorAPOStatusUnsupportedFormat = 3,
    DSPMonitorAPOStatusBufferTooLarge = 4,
    DSPMonitorAPOStatusProcessingFailure = 5
};

int32_t dspmonitor_apo_create(
    const char *config_json,
    int32_t sample_rate,
    int32_t channels,
    int32_t max_frames,
    void **out_processor);

int32_t dspmonitor_apo_process(
    void *processor,
    const float *input,
    float *output,
    uint32_t frames);

void dspmonitor_apo_destroy(void *processor);

#ifdef __cplusplus
}
#endif
