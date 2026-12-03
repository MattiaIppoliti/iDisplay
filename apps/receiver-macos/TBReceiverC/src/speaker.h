/* speaker.h: the sender's audio on its way to this Mac's output device.
 *
 * A playout ring (shared-c/playout.h) plus the two rules the session adds:
 *   - Sequenced audio that skips a number means the sender dropped packets.
 *     What is queued is then stale, so it is discarded and playback restarts
 *     from the new packet.
 *   - A latency probe stamp rides on one PCM frame. It is reported back only
 *     by the read that plays that frame, so the sender measures audio that
 *     was heard. A stamp whose frame was discarded is dropped silently.
 *
 * The reader thread writes and the device callback reads; the caller
 * serialises every call, as with the ring itself. */

#ifndef TB_SPEAKER_H
#define TB_SPEAKER_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#include "../../../shared-c/playout.h"

/* Frames queued before playback starts: 10 ms at 48 kHz. */
#define TB_SPEAKER_PREBUFFER 480u

struct tb_speaker {
    struct ids_playout ring;
    uint64_t written;       /* frames ever written */
    uint64_t stamped_frame; /* which of them carries the stamp */
    uint32_t stamp;         /* waiting to be heard; 0 is none */
    uint32_t sequence;
    bool have_sequence;
};

/* Empties the speaker for a new session. storage holds `frames` stereo
 * signed 16-bit frames. */
static inline void tb_speaker_init(struct tb_speaker *s, void *storage, size_t frames) {
    *s = (struct tb_speaker){ .ring = ids_playout_init(storage, frames, 4) };
}

/* Call before the write of a SEQUENCED_AUDIO packet with its number. */
static inline void tb_speaker_sequence(struct tb_speaker *s, uint32_t sequence) {
    if (s->have_sequence && sequence != s->sequence + 1u) {
        s->ring.discarded += s->ring.count;
        ids_playout_drop(&s->ring, s->ring.count);
        s->ring.primed = false;
        s->stamp = 0;
    }
    s->sequence = sequence;
    s->have_sequence = true;
}

/* Queues PCM. A non-zero stamp attaches to its first frame. */
static inline void tb_speaker_write(struct tb_speaker *s, const void *pcm, size_t frames, uint32_t stamp) {
    if (stamp) {
        s->stamped_frame = s->written;
        s->stamp = stamp;
    }
    s->written += frames;
    ids_playout_write(&s->ring, pcm, frames);
}

/* Fills `out` with `frames` frames, silence where the ring runs dry. Returns
 * the stamp whose frame was just played, once, or 0. */
static inline uint32_t tb_speaker_read(struct tb_speaker *s, void *out, size_t frames) {
    const size_t played = ids_playout_read(&s->ring, out, frames, TB_SPEAKER_PREBUFFER);
    const uint64_t end = s->written - s->ring.count;
    uint32_t heard = 0;
    if (s->stamp && s->stamped_frame < end) {
        if (s->stamped_frame >= end - played) heard = s->stamp;
        s->stamp = 0;
    }
    return heard;
}

#endif
