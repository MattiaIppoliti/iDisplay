#ifndef IDISPLAY_IMAC5K_AUDIO_H
#define IDISPLAY_IMAC5K_AUDIO_H

#include <stdbool.h>
#include <stdint.h>

struct idisplay_audio_sink;

int idisplay_audio_sink_create(struct idisplay_audio_sink **out_sink);
void idisplay_audio_sink_destroy(struct idisplay_audio_sink *sink);

bool idisplay_audio_sink_master_pts(
    const struct idisplay_audio_sink *sink,
    uint64_t *source_pts_nanos);

double idisplay_audio_sink_buffer_error_ms(
    const struct idisplay_audio_sink *sink);

int idisplay_audio_self_test(void);

#endif
