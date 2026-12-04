/* decoder_vt.c: H.264 and HEVC through VideoToolbox, with no FFmpeg.
 *
 * The sender's packets are already what VideoToolbox takes: parameter sets
 * as bare NAL units and frames as 4-byte length-prefixed NAL units. The
 * FFmpeg decoder (decoder.c) rewrites them to Annex B so that FFmpeg's
 * VideoToolbox bridge can rewrite them back. This file hands them over as
 * they come, and the receiver built with TB_DECODER=videotoolbox links no
 * libavcodec, libavutil or libswscale.
 *
 * Decoding stays synchronous, as in decoder.c: tb_dec_feed_frame returns
 * after the frame callback has run. VideoToolbox picks the hardware decoder
 * when the Mac has one for the stream and its own software decoder
 * otherwise.
 */

#include "decoder.h"

#include <CoreMedia/CoreMedia.h>
#include <CoreVideo/CoreVideo.h>
#include <VideoToolbox/VideoToolbox.h>

#include <stdio.h>
#include <stdlib.h>
#include <string.h>

/* Parameter sets in one payload: HEVC sends three, H.264 two. */
#define TB_DEC_MAX_PARAM_SETS 16

/* The frame's stamp rides through VideoToolbox as the frame's refcon. */
_Static_assert(sizeof(void *) >= sizeof(int64_t), "a stamp must fit a pointer");

struct tb_decoder {
    tb_frame_cb   cb;
    tb_pixbuf_cb  pixbuf_cb;
    void         *ud;

    /* The payload the session was opened with: the sender repeats it with
     * every keyframe and an identical one must not reopen anything. */
    uint8_t      *params;
    size_t        params_size;

    CMVideoFormatDescriptionRef format;
    VTDecompressionSessionRef   session;
    unsigned      failed_frames;
    /* Set by the output callback when the frame in flight became a picture. */
    int           delivered;
    /* A frame failed in this session. What a decoder does next differs:
     * the hardware ones decode the following keyframe, the software H.264
     * decoder on Intel accepts it and shows nothing. The parameter sets
     * that come with the next keyframe open a new session instead of
     * finding out. */
    int           stale;
};

static uint32_t read_be32(const uint8_t *p) {
    return ((uint32_t)p[0] << 24) | ((uint32_t)p[1] << 16) | ((uint32_t)p[2] << 8) | p[3];
}

static void on_frame(void *refcon, void *frame_refcon, OSStatus status,
                     VTDecodeInfoFlags flags, CVImageBufferRef image,
                     CMTime pts, CMTime duration) {
    (void)flags; (void)pts; (void)duration;
    struct tb_decoder *d = (struct tb_decoder *)refcon;
    if (status != noErr || !image) {
        /* A lost reference frame fails every frame up to the next keyframe:
         * say so once per run of failures, not sixty times a second. */
        if (d->failed_frames++ == 0) {
            fprintf(stderr, "[dec] VideoToolbox could not decode a frame (%d)\n", (int)status);
        }
        return;
    }
    d->failed_frames = 0;
    d->delivered = 1;
    int64_t stamp = (int64_t)(intptr_t)frame_refcon;
    CVPixelBufferRef pb = (CVPixelBufferRef)image;
    if (d->pixbuf_cb) {
        d->pixbuf_cb((void *)pb, stamp, d->ud);
        return;
    }
    if (!d->cb) return;
    if (CVPixelBufferLockBaseAddress(pb, kCVPixelBufferLock_ReadOnly) != kCVReturnSuccess) return;
    d->cb((const uint8_t *)CVPixelBufferGetBaseAddressOfPlane(pb, 0),
          (int)CVPixelBufferGetBytesPerRowOfPlane(pb, 0),
          (const uint8_t *)CVPixelBufferGetBaseAddressOfPlane(pb, 1),
          (int)CVPixelBufferGetBytesPerRowOfPlane(pb, 1),
          (int)CVPixelBufferGetWidth(pb), (int)CVPixelBufferGetHeight(pb),
          stamp, d->ud);
    CVPixelBufferUnlockBaseAddress(pb, kCVPixelBufferLock_ReadOnly);
}

static void close_session(struct tb_decoder *d) {
    if (!d->session) return;
    VTDecompressionSessionWaitForAsynchronousFrames(d->session);
    VTDecompressionSessionInvalidate(d->session);
    CFRelease(d->session);
    d->session = NULL;
}

/* Opens a session for d->format. The display code reads two NV12 planes of
 * 8-bit video-range samples, so that is what VideoToolbox is asked for,
 * whatever the stream carries. */
static int open_session(struct tb_decoder *d) {
    close_session(d);

    const int32_t pixel_format = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange;
    CFNumberRef format_number = CFNumberCreate(NULL, kCFNumberSInt32Type, &pixel_format);
    CFDictionaryRef surface = CFDictionaryCreate(NULL, NULL, NULL, 0,
        &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
    const void *image_keys[] = { kCVPixelBufferPixelFormatTypeKey, kCVPixelBufferIOSurfacePropertiesKey };
    const void *image_values[] = { format_number, surface };
    CFDictionaryRef image = CFDictionaryCreate(NULL, image_keys, image_values, 2,
        &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
    const void *spec_keys[] = { kVTVideoDecoderSpecification_EnableHardwareAcceleratedVideoDecoder };
    /* IDISPLAY_SOFTWARE_DECODER=1 keeps VideoToolbox off the hardware
     * decoder: the test runs both, and it rules the GPU in or out when a
     * picture is wrong. */
    const char *software = getenv("IDISPLAY_SOFTWARE_DECODER");
    const void *spec_values[] = { software && strcmp(software, "1") == 0 ? kCFBooleanFalse : kCFBooleanTrue };
    CFDictionaryRef spec = CFDictionaryCreate(NULL, spec_keys, spec_values, 1,
        &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);

    const VTDecompressionOutputCallbackRecord output = { on_frame, d };
    OSStatus status = VTDecompressionSessionCreate(NULL, d->format, spec, image, &output, &d->session);
    CFRelease(spec);
    CFRelease(image);
    CFRelease(surface);
    CFRelease(format_number);
    if (status != noErr || !d->session) {
        fprintf(stderr, "[dec] VTDecompressionSessionCreate failed (%d)\n", (int)status);
        d->session = NULL;
        return -1;
    }
    VTSessionSetProperty(d->session, kVTDecompressionPropertyKey_RealTime, kCFBooleanTrue);
    d->failed_frames = 0;
    d->stale = 0;

    CFBooleanRef hardware = NULL;
    VTSessionCopyProperty(d->session, kVTDecompressionPropertyKey_UsingHardwareAcceleratedVideoDecoder,
                          NULL, &hardware);
    const CMVideoDimensions size = CMVideoFormatDescriptionGetDimensions(d->format);
    fprintf(stderr, "[dec] VideoToolbox %s %dx%d, %s decoder\n",
            CMFormatDescriptionGetMediaSubType(d->format) == kCMVideoCodecType_HEVC ? "HEVC" : "H.264",
            (int)size.width, (int)size.height,
            hardware == kCFBooleanTrue ? "hardware" : "software");
    if (hardware) CFRelease(hardware);
    return 0;
}

/* payload: [codec: 1 = H.264, 2 = HEVC][count] then per set [BE32 size][bytes]. */
static CMVideoFormatDescriptionRef format_from_payload(const uint8_t *payload, size_t len) {
    if (len < 2) return NULL;
    const uint8_t codec = payload[0];
    const size_t count = payload[1];
    if (count == 0 || count > TB_DEC_MAX_PARAM_SETS) return NULL;

    const uint8_t *sets[TB_DEC_MAX_PARAM_SETS];
    size_t sizes[TB_DEC_MAX_PARAM_SETS];
    size_t off = 2;
    for (size_t i = 0; i < count; i++) {
        if (len - off < 4) return NULL;
        const size_t size = read_be32(payload + off);
        off += 4;
        if (size == 0 || size > len - off) return NULL;
        sets[i] = payload + off;
        sizes[i] = size;
        off += size;
    }

    CMVideoFormatDescriptionRef format = NULL;
    OSStatus status;
    if (codec == 1) {
        status = CMVideoFormatDescriptionCreateFromH264ParameterSets(
            NULL, count, sets, sizes, 4, &format);
    } else if (codec == 2) {
        status = CMVideoFormatDescriptionCreateFromHEVCParameterSets(
            NULL, count, sets, sizes, 4, NULL, &format);
    } else {
        fprintf(stderr, "[dec] unsupported codec marker %u\n", (unsigned)codec);
        return NULL;
    }
    if (status != noErr) {
        fprintf(stderr, "[dec] the parameter sets do not describe a stream (%d)\n", (int)status);
        return NULL;
    }
    return format;
}

struct tb_decoder *tb_dec_create(tb_frame_cb cb, void *ud) {
    struct tb_decoder *d = (struct tb_decoder *)calloc(1, sizeof(*d));
    if (!d) return NULL;
    d->cb = cb;
    d->ud = ud;
    return d;
}

void tb_dec_set_pixbuf_cb(struct tb_decoder *d, tb_pixbuf_cb cb) {
    if (d) d->pixbuf_cb = cb;
}

int tb_dec_supports_hevc_hwdecode(void) {
    return VTIsHardwareDecodeSupported(kCMVideoCodecType_HEVC) ? 1 : 0;
}

/* macOS has carried a software HEVC decoder since 10.13, older than any
 * system this receiver runs on. */
int tb_dec_supports_hevc_softwaredecode(void) {
    return 1;
}

void tb_dec_reset(struct tb_decoder *d) {
    if (!d) return;
    close_session(d);
    if (d->format) CFRelease(d->format);
    d->format = NULL;
    free(d->params);
    d->params = NULL;
    d->params_size = 0;
}

void tb_dec_destroy(struct tb_decoder *d) {
    if (!d) return;
    tb_dec_reset(d);
    free(d);
}

int tb_dec_set_param_sets(struct tb_decoder *d, const uint8_t *payload, size_t len) {
    if (!d || !payload) return -1;
    if (d->session && d->params && d->params_size == len && memcmp(d->params, payload, len) == 0) {
        if (!d->stale) return 0;
        fprintf(stderr, "[dec] reopening the decoder after a failed frame\n");
        return open_session(d);
    }

    CMVideoFormatDescriptionRef format = format_from_payload(payload, len);
    uint8_t *copy = format ? (uint8_t *)malloc(len) : NULL;
    if (!format || !copy) {
        if (format) CFRelease(format);
        fprintf(stderr, "[dec] parameter sets rejected\n");
        return -1;
    }
    memcpy(copy, payload, len);
    free(d->params);
    d->params = copy;
    d->params_size = len;

    /* New parameter sets a running session can decode (the same size and
     * profile, as after an encoder restart) keep the session. */
    const int reusable = d->session && !d->stale &&
        VTDecompressionSessionCanAcceptFormatDescription(d->session, format);
    if (d->format) CFRelease(d->format);
    d->format = format;
    if (reusable) return 0;

    fprintf(stderr, "[dec] param sets changed, opening decoder\n");
    return open_session(d);
}

static OSStatus decode(struct tb_decoder *d, const uint8_t *avcc, size_t len, int64_t stamp) {
    /* VideoToolbox may hold the sample past this call, so it gets its own
     * copy of the bytes rather than a view of the caller's buffer. */
    CMBlockBufferRef block = NULL;
    OSStatus status = CMBlockBufferCreateWithMemoryBlock(
        NULL, NULL, len, kCFAllocatorDefault, NULL, 0, len, kCMBlockBufferAssureMemoryNowFlag, &block);
    if (status == noErr) status = CMBlockBufferReplaceDataBytes(avcc, block, 0, len);

    CMSampleBufferRef sample = NULL;
    if (status == noErr) {
        const size_t sample_size = len;
        status = CMSampleBufferCreateReady(NULL, block, d->format, 1, 0, NULL, 1, &sample_size, &sample);
    }
    if (status == noErr) {
        VTDecodeInfoFlags info = 0;
        d->delivered = 0;
        status = VTDecompressionSessionDecodeFrame(
            d->session, sample, 0, (void *)(intptr_t)stamp, &info);
        /* The call can succeed while the callback reports the failure, or
         * while no picture comes out at all. */
        if (status == noErr && !d->delivered) status = kVTVideoDecoderBadDataErr;
    }
    if (sample) CFRelease(sample);
    if (block) CFRelease(block);
    return status;
}

int tb_dec_feed_frame(struct tb_decoder *d, const uint8_t *avcc, size_t len, int64_t stamp) {
    if (!d || !d->session || !d->format || !avcc || len == 0) return -1;

    OSStatus status = decode(d, avcc, len, stamp);
    /* The session dies when the GPU that hosts it goes away (sleep, a
     * graphics switch). A new one decodes again from the next keyframe. */
    if (status == kVTInvalidSessionErr || status == kVTVideoDecoderMalfunctionErr) {
        fprintf(stderr, "[dec] VideoToolbox session lost (%d), reopening\n", (int)status);
        if (open_session(d) != 0) return -1;
        status = decode(d, avcc, len, stamp);
    }
    if (status == noErr) return 0;
    d->stale = 1;
    return -1;
}
