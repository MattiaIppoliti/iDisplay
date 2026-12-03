#include "speaker.h"

#include <stdio.h>

static int checks;
static int failures;

#define CHECK(condition) do { \
    checks++; \
    if (!(condition)) { \
        failures++; \
        fprintf(stderr, "FAIL %s:%d: %s\n", __FILE__, __LINE__, #condition); \
    } \
} while (0)

static int16_t storage[4096][2];
static int16_t out[480][2];

/* `frames` stereo frames that all carry `value`. */
static const void *tone(int16_t value, size_t frames) {
    static int16_t pcm[4096][2];
    for (size_t i = 0; i < frames; i++) pcm[i][0] = pcm[i][1] = value;
    return pcm;
}

static struct tb_speaker fresh(void) {
    struct tb_speaker s;
    tb_speaker_init(&s, storage, 4096);
    return s;
}

int main(void) {
    /* A stamp is acknowledged by the read that plays its first frame, once. */
    struct tb_speaker s = fresh();
    tb_speaker_write(&s, tone(11, 480), 480, 7);
    CHECK(tb_speaker_read(&s, out, 480) == 7);
    CHECK(out[0][0] == 11 && out[479][1] == 11);
    CHECK(tb_speaker_read(&s, out, 480) == 0);
    CHECK(out[0][0] == 0); /* nothing queued: silence */

    /* It waits for the frame it belongs to. */
    s = fresh();
    tb_speaker_write(&s, tone(1, 480), 480, 0);
    tb_speaker_write(&s, tone(2, 480), 480, 9);
    CHECK(tb_speaker_read(&s, out, 480) == 0 && out[0][0] == 1);
    CHECK(tb_speaker_read(&s, out, 480) == 9 && out[0][0] == 2);
    CHECK(tb_speaker_read(&s, out, 480) == 0);

    /* Below the 10 ms prebuffer nothing plays, so nothing is acknowledged yet. */
    s = fresh();
    tb_speaker_write(&s, tone(3, 100), 100, 5);
    CHECK(tb_speaker_read(&s, out, 480) == 0 && out[0][0] == 0);
    tb_speaker_write(&s, tone(3, 400), 400, 0);
    CHECK(tb_speaker_read(&s, out, 480) == 5 && out[0][0] == 3);

    /* After a stall the ring keeps only the newest audio. A stamp on a frame
     * that was thrown away was never heard and must not be acknowledged. */
    s = fresh();
    tb_speaker_write(&s, tone(4, 2400), 2400, 3);
    CHECK(tb_speaker_read(&s, out, 480) == 0);
    CHECK(s.ring.discarded == 1440);
    CHECK(tb_speaker_read(&s, out, 480) == 0);

    /* Consecutive sequence numbers queue normally, also across the wrap. */
    s = fresh();
    tb_speaker_sequence(&s, 0xFFFFFFFFu);
    tb_speaker_write(&s, tone(1, 480), 480, 0);
    tb_speaker_sequence(&s, 0);
    tb_speaker_write(&s, tone(2, 480), 480, 0);
    CHECK(s.ring.count == 960 && s.ring.discarded == 0);

    /* A gap means the sender dropped audio: what is queued is stale. Playback
     * restarts from the new packet and the pending stamp is forgotten. */
    s = fresh();
    tb_speaker_sequence(&s, 10);
    tb_speaker_write(&s, tone(1, 480), 480, 0);
    tb_speaker_sequence(&s, 11);
    tb_speaker_write(&s, tone(2, 480), 480, 4);
    tb_speaker_sequence(&s, 13);
    CHECK(s.ring.count == 0 && s.ring.discarded == 960);
    tb_speaker_write(&s, tone(3, 480), 480, 0);
    CHECK(tb_speaker_read(&s, out, 480) == 0 && out[0][0] == 3 && out[479][0] == 3);

    /* A stamp that arrives with the first packet after the gap still counts. */
    s = fresh();
    tb_speaker_sequence(&s, 1);
    tb_speaker_write(&s, tone(1, 480), 480, 0);
    tb_speaker_sequence(&s, 5);
    tb_speaker_write(&s, tone(2, 480), 480, 8);
    CHECK(tb_speaker_read(&s, out, 480) == 8 && out[0][0] == 2);

    /* A new session starts clean: no stamp, no sequence to compare against. */
    tb_speaker_sequence(&s, 6);
    tb_speaker_write(&s, tone(5, 480), 480, 2);
    tb_speaker_init(&s, storage, 4096);
    CHECK(s.ring.count == 0);
    tb_speaker_sequence(&s, 900);
    tb_speaker_write(&s, tone(6, 480), 480, 0);
    CHECK(s.ring.count == 480 && s.ring.discarded == 0);
    CHECK(tb_speaker_read(&s, out, 480) == 0 && out[0][0] == 6);

    if (failures) {
        fprintf(stderr, "speaker tests: %d checks, %d failures\n", checks, failures);
        return 1;
    }
    printf("speaker tests: %d checks, 0 failures\n", checks);
    return 0;
}
