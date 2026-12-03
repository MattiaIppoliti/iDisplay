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
    if (q->count >= prebuffer) q->primed = true;
    size_t available = q->primed ? q->count : 0;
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
