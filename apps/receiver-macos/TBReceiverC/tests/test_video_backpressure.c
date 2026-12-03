#include "decoder.h"
#include "proto.h"
#include "video_pipeline.h"
#include <assert.h>
#include <dispatch/dispatch.h>
#include <stdio.h>
#include <unistd.h>

/* Hold the first decode while the reader fills the remaining two slots. */
struct tb_decoder { int frames, params; };
static struct tb_decoder decoder;
static dispatch_semaphore_t resume_decode, drained;
struct tb_decoder *tb_dec_create(tb_frame_cb cb, void *ud) { return &decoder; }
void tb_dec_destroy(struct tb_decoder *d) {}
void tb_dec_reset(struct tb_decoder *d) {}
void tb_dec_set_pixbuf_cb(struct tb_decoder *d, tb_pixbuf_cb cb) {}

int tb_dec_set_param_sets(struct tb_decoder *d, const uint8_t *p, size_t size) {
    d->params++;
    return 0;
}

int tb_dec_feed_frame(struct tb_decoder *d, const uint8_t *bytes, size_t size, int64_t stamp) {
    if (!d->frames) dispatch_semaphore_wait(resume_decode, DISPATCH_TIME_FOREVER);
    d->frames++;
    if (d->frames == 3) dispatch_semaphore_signal(drained);
    return 0;
}

static void exercise(uint8_t codec, uint8_t idr, uint8_t delta) {
    decoder = (struct tb_decoder){0};
    struct tb_video *v = tb_video_create();
    assert(v);
    uint8_t params[] = { codec, 0 };
    uint8_t keyframe[] = { 0, 0, 0, 2, idr, 1 };
    uint8_t dependent[] = { 0, 0, 0, 2, delta, 1 };
    assert(!tb_video_submit(v, TB_PKT_PARAM_SETS, params, sizeof(params), 0));
    assert(!tb_video_submit(v, TB_PKT_FRAME, keyframe, sizeof(keyframe), 0));
    for (int i = 0; i < 2; i++)
        assert(!tb_video_submit(v, TB_PKT_FRAME, dependent, sizeof(dependent), 0));
    assert(tb_video_submit(v, TB_PKT_FRAME, dependent, sizeof(dependent), 0) == 1);
    /* A fresh format may arrive while all decode slots are still occupied. */
    assert(!tb_video_submit(v, TB_PKT_PARAM_SETS, params, sizeof(params), 0));
    assert(tb_video_submit(v, TB_PKT_FRAME, keyframe, sizeof(keyframe), 0) == 1);
    dispatch_semaphore_signal(resume_decode);
    assert(!dispatch_semaphore_wait(drained, dispatch_time(DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC)));
    assert(tb_video_submit(v, TB_PKT_FRAME, dependent, sizeof(dependent), 0) == 1);
    assert(!tb_video_submit(v, TB_PKT_FRAME, keyframe, sizeof(keyframe), 0));
    assert(!tb_video_submit(v, TB_PKT_FRAME, dependent, sizeof(dependent), 0));
    tb_video_destroy(v);
    assert(decoder.params == 2 && decoder.frames == 5);
}

int main(void) {
    alarm(5);
    resume_decode = dispatch_semaphore_create(0);
    drained = dispatch_semaphore_create(0);
    exercise(1, 0x65, 0x41);
    exercise(2, 19 << 1, 1 << 1);
    dispatch_release(drained);
    dispatch_release(resume_decode);
    puts("blocked decoder: reader stays available and H.264/HEVC resume at a keyframe");
    return 0;
}
