#include "proto.h"
#include "../../../shared-c/playout.h"
#include <assert.h>
#include <stdio.h>
#ifdef __APPLE__
#include "keyboard_capture.h"
#endif

static void playout(void) {
    int16_t storage[4096][2], input[5000][2], output[480][2];
    for (int i = 0; i < 5000; i++) input[i][0] = input[i][1] = (int16_t)i;
    struct ids_playout q = ids_playout_init(storage, 4096, 4);
    ids_playout_write(&q, input, 100);
    assert(ids_playout_read(&q, output, 480, 480) == 0);
    assert(output[0][0] == 0 && q.count == 100);
    ids_playout_write(&q, input + 100, 400);
    assert(ids_playout_read(&q, output, 480, 480) == 480);
    assert(output[479][0] == 479 && q.count == 20);
    assert(ids_playout_read(&q, output, 480, 480) == 20);
    assert(output[19][1] == 499 && output[20][1] == 0 && q.underruns == 1);
    ids_playout_write(&q, input, 5000);
    ids_playout_read(&q, output, 480, 480);
    assert(q.discarded == 5000 - IDS_AUDIO_TARGET);
    assert(output[0][0] == 5000 - IDS_AUDIO_TARGET);
    for (int i = 0; i < 2000; i++) {
        ids_playout_write(&q, input, 480 + (i % 3 == 0));
        ids_playout_read(&q, output, 480, 480);
    }
    assert(q.count < IDS_AUDIO_TARGET && q.discarded == 5000 - IDS_AUDIO_TARGET);
}

static void probe(void) {
    struct ids_latency p = {0};
    uint32_t first = ids_probe_start(&p, UINT32_MAX - 100);
    assert(first && !ids_probe_start(&p, 5));
    uint32_t next = ids_probe_start(&p, 600);
    assert(next && ids_probe_echo(&p, next, 605));
    assert(ids_probe_echo(&p, first, 620) && !ids_probe_echo(&p, first, 621));
    assert(ids_probe_percentile(&p, 50) == 5 && ids_probe_percentile(&p, 95) == 721);
}

int main(void) {
    playout();
    probe();
#ifdef __APPLE__
    assert(tb_key_actions(kCGEventKeyDown, 0, 0, 1).first == IDS_KEY_REPEAT);
    assert(tb_key_actions(kCGEventFlagsChanged, 0x36, NX_DEVICELCMDKEYMASK, 0).first == IDS_KEY_UP);
    assert(tb_key_actions(kCGEventFlagsChanged, 0x39, 0, 0).count == 2);
    assert(tb_key_actions(kCGEventFlagsChanged, 0x3f, 0, 0).count == 0);
#endif
    puts("realtime: playout recovery, drift, sampled latency and keyboard transitions passed");
}
