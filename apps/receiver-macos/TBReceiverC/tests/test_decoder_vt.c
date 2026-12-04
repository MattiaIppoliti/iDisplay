/* The VideoToolbox decoder against real streams: this Mac's encoder makes
 * H.264 and HEVC, the test packs them the way the sender does (PARAM_SETS
 * payload, length-prefixed frames) and checks every picture that comes back.
 */
#include <CoreMedia/CoreMedia.h>
#include <CoreVideo/CoreVideo.h>
#include <VideoToolbox/VideoToolbox.h>

#include <assert.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "decoder.h"

enum { WIDTH = 320, HEIGHT = 240, FRAMES = 8, KEYFRAME_EVERY = 4 };

struct encoded {
    uint8_t *bytes;
    size_t size;
    int keyframe;
};

struct stream {
    uint8_t codec; /* 1 = H.264, 2 = HEVC, as in PARAM_SETS */
    uint8_t params[4096];
    size_t params_size;
    struct encoded frames[FRAMES];
    int count;
};

/* A diagonal ramp that moves with the frame number, inside video range. */
static uint8_t luma(int frame, int x, int y) {
    return (uint8_t)(16 + ((x + y + frame * 8) % 200));
}

static CVPixelBufferRef picture(int frame) {
    CFDictionaryRef empty = CFDictionaryCreate(NULL, NULL, NULL, 0,
        &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
    const void *keys[] = { kCVPixelBufferIOSurfacePropertiesKey };
    const void *values[] = { empty };
    CFDictionaryRef attributes = CFDictionaryCreate(NULL, keys, values, 1,
        &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
    CVPixelBufferRef pb = NULL;
    assert(CVPixelBufferCreate(NULL, WIDTH, HEIGHT, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                               attributes, &pb) == kCVReturnSuccess);
    CFRelease(attributes);
    CFRelease(empty);
    assert(CVPixelBufferLockBaseAddress(pb, 0) == kCVReturnSuccess);
    uint8_t *y = CVPixelBufferGetBaseAddressOfPlane(pb, 0);
    const size_t y_stride = CVPixelBufferGetBytesPerRowOfPlane(pb, 0);
    for (int row = 0; row < HEIGHT; row++) {
        for (int column = 0; column < WIDTH; column++) y[row * y_stride + column] = luma(frame, column, row);
    }
    uint8_t *uv = CVPixelBufferGetBaseAddressOfPlane(pb, 1);
    const size_t uv_stride = CVPixelBufferGetBytesPerRowOfPlane(pb, 1);
    for (int row = 0; row < HEIGHT / 2; row++) memset(uv + row * uv_stride, 128, WIDTH);
    CVPixelBufferUnlockBaseAddress(pb, 0);
    return pb;
}

static void append_param_set(struct stream *s, const uint8_t *bytes, size_t size) {
    assert(s->params_size + 4 + size <= sizeof(s->params));
    s->params[s->params_size++] = (uint8_t)(size >> 24);
    s->params[s->params_size++] = (uint8_t)(size >> 16);
    s->params[s->params_size++] = (uint8_t)(size >> 8);
    s->params[s->params_size++] = (uint8_t)size;
    memcpy(s->params + s->params_size, bytes, size);
    s->params_size += size;
    s->params[1]++;
}

static void on_encoded(void *refcon, void *frame_refcon, OSStatus status,
                       VTEncodeInfoFlags flags, CMSampleBufferRef sample) {
    struct stream *s = refcon;
    assert(status == noErr && sample);
    assert(s->count < FRAMES);

    if (s->params_size == 0) {
        CMFormatDescriptionRef format = CMSampleBufferGetFormatDescription(sample);
        s->params[0] = s->codec;
        s->params[1] = 0;
        s->params_size = 2;
        size_t count = 0;
        int header = 0;
        const uint8_t *bytes = NULL;
        size_t size = 0;
        if (s->codec == 1) {
            assert(CMVideoFormatDescriptionGetH264ParameterSetAtIndex(format, 0, NULL, NULL, &count, &header) == noErr);
            for (size_t i = 0; i < count; i++) {
                assert(CMVideoFormatDescriptionGetH264ParameterSetAtIndex(format, i, &bytes, &size, NULL, NULL) == noErr);
                append_param_set(s, bytes, size);
            }
        } else {
            assert(CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(format, 0, NULL, NULL, &count, &header) == noErr);
            for (size_t i = 0; i < count; i++) {
                assert(CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(format, i, &bytes, &size, NULL, NULL) == noErr);
                append_param_set(s, bytes, size);
            }
        }
        assert(header == 4);
    }

    CMBlockBufferRef block = CMSampleBufferGetDataBuffer(sample);
    struct encoded *frame = &s->frames[s->count++];
    frame->size = CMBlockBufferGetDataLength(block);
    frame->bytes = malloc(frame->size);
    assert(frame->bytes);
    assert(CMBlockBufferCopyDataBytes(block, 0, frame->size, frame->bytes) == noErr);

    frame->keyframe = 1;
    CFArrayRef attachments = CMSampleBufferGetSampleAttachmentsArray(sample, false);
    if (attachments && CFArrayGetCount(attachments) > 0) {
        CFDictionaryRef first = CFArrayGetValueAtIndex(attachments, 0);
        if (CFDictionaryGetValue(first, kCMSampleAttachmentKey_NotSync) == kCFBooleanTrue) frame->keyframe = 0;
    }
}

/* 0 when this Mac has no encoder for the codec. */
static int encode(struct stream *s, CMVideoCodecType type) {
    VTCompressionSessionRef session = NULL;
    if (VTCompressionSessionCreate(NULL, WIDTH, HEIGHT, type, NULL, NULL, NULL,
                                   on_encoded, s, &session) != noErr) return 0;
    const int32_t interval = KEYFRAME_EVERY;
    const int32_t bitrate = 4000000;
    CFNumberRef interval_number = CFNumberCreate(NULL, kCFNumberSInt32Type, &interval);
    CFNumberRef bitrate_number = CFNumberCreate(NULL, kCFNumberSInt32Type, &bitrate);
    VTSessionSetProperty(session, kVTCompressionPropertyKey_RealTime, kCFBooleanTrue);
    VTSessionSetProperty(session, kVTCompressionPropertyKey_AllowFrameReordering, kCFBooleanFalse);
    VTSessionSetProperty(session, kVTCompressionPropertyKey_MaxKeyFrameInterval, interval_number);
    VTSessionSetProperty(session, kVTCompressionPropertyKey_AverageBitRate, bitrate_number);
    CFRelease(interval_number);
    CFRelease(bitrate_number);

    for (int i = 0; i < FRAMES; i++) {
        CVPixelBufferRef pb = picture(i);
        assert(VTCompressionSessionEncodeFrame(session, pb, CMTimeMake(i, 60), CMTimeMake(1, 60),
                                               NULL, NULL, NULL) == noErr);
        CVPixelBufferRelease(pb);
    }
    assert(VTCompressionSessionCompleteFrames(session, kCMTimeInvalid) == noErr);
    VTCompressionSessionInvalidate(session);
    CFRelease(session);
    assert(s->count == FRAMES);
    assert(s->frames[0].keyframe && s->frames[KEYFRAME_EVERY].keyframe);
    return 1;
}

struct seen {
    int pictures;
    int64_t stamp;
    int width, height;
    double error; /* mean absolute luma difference from the source */
    int source_frame;
};

static void measure(struct seen *seen, const uint8_t *y, int stride, int width, int height, int64_t stamp) {
    seen->pictures++;
    seen->stamp = stamp;
    seen->width = width;
    seen->height = height;
    uint64_t total = 0;
    for (int row = 0; row < height && row < HEIGHT; row++) {
        for (int column = 0; column < width && column < WIDTH; column++) {
            total += (uint64_t)abs((int)y[row * stride + column] - (int)luma(seen->source_frame, column, row));
        }
    }
    seen->error = (double)total / (WIDTH * HEIGHT);
}

static void on_planes(const uint8_t *y, int y_stride, const uint8_t *uv, int uv_stride,
                      int width, int height, int64_t stamp, void *ud) {
    assert(uv && uv_stride >= width);
    measure(ud, y, y_stride, width, height, stamp);
}

static void on_pixel_buffer(void *buffer, int64_t stamp, void *ud) {
    CVPixelBufferRef pb = buffer;
    assert(CVPixelBufferGetPixelFormatType(pb) == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange);
    assert(CVPixelBufferLockBaseAddress(pb, kCVPixelBufferLock_ReadOnly) == kCVReturnSuccess);
    measure(ud, CVPixelBufferGetBaseAddressOfPlane(pb, 0), (int)CVPixelBufferGetBytesPerRowOfPlane(pb, 0),
            (int)CVPixelBufferGetWidth(pb), (int)CVPixelBufferGetHeight(pb), stamp);
    CVPixelBufferUnlockBaseAddress(pb, kCVPixelBufferLock_ReadOnly);
}

static void decode_all(const struct stream *s, int through_pixel_buffers) {
    struct seen seen = {0};
    struct tb_decoder *d = tb_dec_create(on_planes, &seen);
    assert(d);
    if (through_pixel_buffers) tb_dec_set_pixbuf_cb(d, on_pixel_buffer);

    /* Nothing decodes before the parameter sets. */
    assert(tb_dec_feed_frame(d, s->frames[0].bytes, s->frames[0].size, 1) == -1);
    assert(seen.pictures == 0);

    for (int i = 0; i < s->count; i++) {
        /* The sender repeats the parameter sets with every keyframe. */
        if (s->frames[i].keyframe) assert(tb_dec_set_param_sets(d, s->params, s->params_size) == 0);
        seen.source_frame = i;
        const int64_t stamp = 0x0102030405060700 + i;
        assert(tb_dec_feed_frame(d, s->frames[i].bytes, s->frames[i].size, stamp) == 0);
        /* Synchronous: the picture is here when the call returns. */
        assert(seen.pictures == i + 1);
        assert(seen.stamp == stamp);
        assert(seen.width == WIDTH && seen.height == HEIGHT);
        if (seen.error >= 6.0) {
            fprintf(stderr, "frame %d differs from its source by %.2f\n", i, seen.error);
            assert(0);
        }
    }

    /* Bytes that are no frame fail without a picture and without breaking
     * the session: the next keyframe decodes. */
    uint8_t garbage[64];
    memset(garbage, 0x5a, sizeof(garbage));
    garbage[0] = garbage[1] = garbage[2] = 0;
    garbage[3] = sizeof(garbage) - 4;
    const int before = seen.pictures;
    assert(tb_dec_feed_frame(d, garbage, sizeof(garbage), 9) == -1);
    assert(seen.pictures == before);
    seen.source_frame = KEYFRAME_EVERY;
    assert(tb_dec_set_param_sets(d, s->params, s->params_size) == 0);
    assert(tb_dec_feed_frame(d, s->frames[KEYFRAME_EVERY].bytes, s->frames[KEYFRAME_EVERY].size, 10) == 0);
    assert(seen.pictures == before + 1 && seen.stamp == 10);

    /* A disconnect forgets the stream. */
    tb_dec_reset(d);
    assert(tb_dec_feed_frame(d, s->frames[0].bytes, s->frames[0].size, 11) == -1);
    assert(seen.pictures == before + 1);
    seen.source_frame = 0;
    assert(tb_dec_set_param_sets(d, s->params, s->params_size) == 0);
    assert(tb_dec_feed_frame(d, s->frames[0].bytes, s->frames[0].size, 12) == 0);
    assert(seen.pictures == before + 2 && seen.stamp == 12);

    tb_dec_destroy(d);
}

static void rejects_bad_parameter_sets(void) {
    struct tb_decoder *d = tb_dec_create(on_planes, NULL);
    assert(d);
    const uint8_t unknown_codec[] = { 9, 1, 0, 0, 0, 1, 0x67 };
    const uint8_t truncated[] = { 1, 2, 0, 0, 0, 9, 0x67 };
    const uint8_t no_sets[] = { 1, 0 };
    const uint8_t empty_set[] = { 1, 1, 0, 0, 0, 0 };
    assert(tb_dec_set_param_sets(d, unknown_codec, sizeof(unknown_codec)) == -1);
    assert(tb_dec_set_param_sets(d, truncated, sizeof(truncated)) == -1);
    assert(tb_dec_set_param_sets(d, no_sets, sizeof(no_sets)) == -1);
    assert(tb_dec_set_param_sets(d, empty_set, sizeof(empty_set)) == -1);
    assert(tb_dec_set_param_sets(d, unknown_codec, 1) == -1);
    tb_dec_destroy(d);
    tb_dec_destroy(NULL);
    tb_dec_reset(NULL);
}

int main(void) {
    rejects_bad_parameter_sets();
    assert(tb_dec_supports_hevc_softwaredecode() == 1);

    static struct stream h264 = { .codec = 1 };
    if (!encode(&h264, kCMVideoCodecType_H264)) {
        puts("test_decoder_vt: skipped, this Mac has no H.264 encoder");
        return 0;
    }
    decode_all(&h264, 0);
    decode_all(&h264, 1);

    static struct stream hevc = { .codec = 2 };
    if (encode(&hevc, kCMVideoCodecType_HEVC)) {
        decode_all(&hevc, 0);
        decode_all(&hevc, 1);
        puts("test_decoder_vt: ok (H.264 and HEVC)");
    } else {
        puts("test_decoder_vt: ok (H.264; this Mac has no HEVC encoder)");
    }
    return 0;
}
