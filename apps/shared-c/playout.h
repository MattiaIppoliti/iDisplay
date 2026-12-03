#ifndef IDISPLAY_PLAYOUT_H
#define IDISPLAY_PLAYOUT_H

#include <stdbool.h>
#include <stdint.h>
#include <string.h>

/* All audio routes run at 48 kHz. Keep the newest samples after a stall.
 * The device callback supplies the clock. The caller serializes access. */
enum { IDS_AUDIO_TARGET = 960, IDS_AUDIO_HIGH_WATER = 1920 };

struct ids_playout {
    unsigned char *storage;
    size_t capacity, stride, head, count;
    bool primed;
    uint64_t underruns, discarded;
    size_t frames_since_adjustment;
};

static inline struct ids_playout ids_playout_init(void *storage, size_t frames, size_t stride)
{
    return (struct ids_playout){ .storage = storage, .capacity = frames, .stride = stride };
}

static inline void ids_playout_drop(struct ids_playout *q, size_t frames)
{
    q->head = (q->head + frames) % q->capacity;
    q->count -= frames;
}

static inline void ids_playout_write(struct ids_playout *q, const void *input, size_t frames)
{
    const unsigned char *bytes = input;
    if (frames > q->capacity) {
        size_t excess = frames - q->capacity;
        bytes += excess * q->stride;
        q->discarded += excess;
        frames = q->capacity;
    }
    size_t room = q->capacity - q->count;
    if (frames > room) {
        ids_playout_drop(q, frames - room);
        q->discarded += frames - room;
    }
    size_t tail = (q->head + q->count) % q->capacity;
    size_t first = frames < q->capacity - tail ? frames : q->capacity - tail;
    memcpy(q->storage + tail * q->stride, bytes, first * q->stride);
    memcpy(q->storage, bytes + first * q->stride, (frames - first) * q->stride);
    q->count += frames;
}

/* Both PCM adapters steer toward the same queue level. ALSA passes this
 * ratio to libsamplerate, SDL and HAL interpolate a single frame when the
 * clocks have accumulated enough phase error. */
static inline double ids_playout_ratio(double buffered, double target)
{
    double ppm = (target - buffered) * 3.0;
    if (ppm > 1500) ppm = 1500;
    if (ppm < -1500) ppm = -1500;
    return 1.0 + ppm / 1000000.0;
}

static inline void ids_playout_interpolate(struct ids_playout *q, unsigned char *dst,
                                           size_t frames, size_t consume)
{
    for (size_t i = 0; i < frames; i++) {
        double pos = (double)i * (consume - 1) / (frames - 1);
        size_t idx = (size_t)pos;
        double fraction = pos - (double)idx;
        const unsigned char *a = q->storage + ((q->head + idx) % q->capacity) * q->stride;
        const unsigned char *b = idx + 1 < consume
            ? q->storage + ((q->head + idx + 1) % q->capacity) * q->stride : a;
        for (size_t ch = 0; ch < 2; ch++) {
            if (q->stride == 4) {
                int16_t x, y;
                memcpy(&x, a + 2 * ch, 2);
                memcpy(&y, b + 2 * ch, 2);
                int16_t v = (int16_t)(x + fraction * (y - x));
                memcpy(dst + 2 * ch, &v, 2);
            } else {
                float x, y;
                memcpy(&x, a + 4 * ch, 4);
                memcpy(&y, b + 4 * ch, 4);
                float v = (float)(x + fraction * ((double)y - x));
                memcpy(dst + 4 * ch, &v, 4);
            }
        }
        dst += q->stride;
    }
}

static inline size_t ids_playout_read(struct ids_playout *q, void *output, size_t frames,
                                      size_t prebuffer)
{
    /* A large HAL callback can itself exceed the ordinary target. */
    size_t target = frames > IDS_AUDIO_TARGET ? frames : IDS_AUDIO_TARGET;
    if (q->count > target + IDS_AUDIO_TARGET) {
        size_t stale = q->count - target;
        ids_playout_drop(q, stale);
        q->discarded += stale;
    }
    if (!q->primed) q->frames_since_adjustment = 0;
    if (q->count >= prebuffer) q->primed = true;
    size_t available = q->primed ? q->count : 0;
    q->frames_since_adjustment += frames;
    if ((q->stride == 4 || q->stride == 8) && frames >= 2 && available >= frames) {
        double ratio = ids_playout_ratio((double)available, (double)(frames + prebuffer));
        double error = (ratio - 1.0) * (double)q->frames_since_adjustment;
        if ((error <= -1.0 && available > frames) || error >= 1.0) {
            size_t consume = error < 0 ? frames + 1 : frames - 1;
            ids_playout_interpolate(q, output, frames, consume);
            ids_playout_drop(q, consume);
            q->frames_since_adjustment = 0;
            return consume;
        }
    }
    size_t take = available < frames ? available : frames;
    size_t first = take < q->capacity - q->head ? take : q->capacity - q->head;
    unsigned char *bytes = output;
    memcpy(bytes, q->storage + q->head * q->stride, first * q->stride);
    memcpy(bytes + first * q->stride, q->storage, (take - first) * q->stride);
    if (take < frames) {
        memset(bytes + take * q->stride, 0, (frames - take) * q->stride);
        if (q->primed) q->underruns++;
        q->primed = false;
    }
    ids_playout_drop(q, take);
    return take;
}
#endif
