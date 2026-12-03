#include "video_pipeline.h"
#include "decoder.h"
#include "proto.h"
#include <dispatch/dispatch.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdlib.h>
#include <string.h>

struct tb_video {
    struct tb_decoder *decoder;
    dispatch_queue_t queue;
    atomic_uint pending;
    pthread_mutex_t mutex;
    CVPixelBufferRef latest;
    int64_t stamp;
    uint64_t decoded, skipped;
};

static void publish(void *buffer, int64_t stamp, void *ctx) {
    struct tb_video *v = ctx;
    pthread_mutex_lock(&v->mutex);
    CVPixelBufferRef previous = v->latest;
    v->latest = CVPixelBufferRetain(buffer);
    v->stamp = stamp;
    v->decoded++;
    if (previous) v->skipped++;
    pthread_mutex_unlock(&v->mutex);
    if (previous) CVPixelBufferRelease(previous);
}

static void copy_planes(const uint8_t *y, int ys, const uint8_t *uv, int uvs,
                        int w, int h, int64_t stamp, void *ctx) {
    CVPixelBufferRef pb = NULL;
    if (CVPixelBufferCreate(NULL, w, h, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                            NULL, &pb) != kCVReturnSuccess) return;
    if (CVPixelBufferLockBaseAddress(pb, 0) == kCVReturnSuccess) {
        for (size_t plane = 0; plane < 2; plane++) {
            uint8_t *dst = CVPixelBufferGetBaseAddressOfPlane(pb, plane);
            size_t stride = CVPixelBufferGetBytesPerRowOfPlane(pb, plane);
            const uint8_t *src = plane ? uv : y;
            for (size_t row = 0; row < CVPixelBufferGetHeightOfPlane(pb, plane); row++) {
                memcpy(dst, src, plane ? 2 * (((size_t)w + 1) / 2) : (size_t)w);
                dst += stride;
                src += plane ? uvs : ys;
            }
        }
        CVPixelBufferUnlockBaseAddress(pb, 0);
        publish(pb, stamp, ctx);
    }
    CVPixelBufferRelease(pb);
}

struct tb_video *tb_video_create(void) {
    struct tb_video *v = calloc(1, sizeof(*v));
    if (!v) return NULL;
    if (pthread_mutex_init(&v->mutex, NULL)) { free(v); return NULL; }
    v->decoder = tb_dec_create(copy_planes, v);
    if (!v->decoder) { pthread_mutex_destroy(&v->mutex); free(v); return NULL; }
    tb_dec_set_pixbuf_cb(v->decoder, publish);
    v->queue = dispatch_queue_create("idisplay.decode",
        dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INTERACTIVE, 0));
    atomic_init(&v->pending, 0);
    return v;
}

struct job { struct tb_video *v; uint8_t type; size_t size; int64_t stamp; uint8_t bytes[]; };

static void decode(void *ctx) {
    struct job *j = ctx;
    if (j->type == TB_PKT_PARAM_SETS) tb_dec_set_param_sets(j->v->decoder, j->bytes, j->size);
    else tb_dec_feed_frame(j->v->decoder, j->bytes, j->size, j->stamp);
    atomic_fetch_sub(&j->v->pending, 1);
    free(j);
}

int tb_video_full(struct tb_video *v) { return atomic_load(&v->pending) >= 3; }

int tb_video_submit(struct tb_video *v, uint8_t type, const uint8_t *bytes, size_t size, int64_t stamp) {
    if (tb_video_full(v)) return -1;
    struct job *j = malloc(sizeof(*j) + size);
    if (!j) return -1;
    j->v = v;
    j->type = type;
    j->size = size;
    j->stamp = stamp;
    memcpy(j->bytes, bytes, size);
    atomic_fetch_add(&v->pending, 1);
    dispatch_async_f(v->queue, j, decode);
    return 0;
}

CVPixelBufferRef tb_video_take(struct tb_video *v, int64_t *stamp, uint64_t *decoded, uint64_t *skipped) {
    pthread_mutex_lock(&v->mutex);
    CVPixelBufferRef pb = v->latest;
    v->latest = NULL;
    *stamp = v->stamp;
    *decoded = v->decoded;
    *skipped = v->skipped;
    pthread_mutex_unlock(&v->mutex);
    return pb;
}

static void reset(void *ctx) {
    struct tb_video *v = ctx;
    tb_dec_reset(v->decoder);
    if (v->latest) CVPixelBufferRelease(v->latest);
    v->latest = NULL;
}

void tb_video_reset(struct tb_video *v) { dispatch_sync_f(v->queue, v, reset); }

void tb_video_destroy(struct tb_video *v) {
    tb_video_reset(v);
    tb_dec_destroy(v->decoder);
    dispatch_release(v->queue);
    pthread_mutex_destroy(&v->mutex);
    free(v);
}
