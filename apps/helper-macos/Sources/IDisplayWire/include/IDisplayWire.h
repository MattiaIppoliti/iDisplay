#ifndef IDISPLAY_WIRE_H
#define IDISPLAY_WIRE_H

#define IDS_AUDIO_PORT 59204
#define IDS_CONTROL_PORT 59203
#define IDS_VIDEO_PORT 59202
#define IDS_FRAME_MAGIC "IDS5K002"
#define IDS_CURSOR_MAGIC "IDSCUR01"
#define IDS_STOP_MAGIC "IDSEND01"
#define IDS_CAP_MAGIC "IDSCAP01"
#define IDS_AUDIO_MAGIC "IDSAUD02"
#define IDS_LOCAL_AUDIO_MAGIC "IDSLOC02"
#define IDS_VOLUME_MAGIC "IDSVOL02"
#define IDS_MUTE_MAGIC "IDSMUT02"
#define IDS_FRAME_HEADER_SIZE 64u
#define IDS_RECT_SIZE 16u
#define IDS_AUDIO_HEADER_SIZE 40u
#define IDS_VIDEO_SLICE_SIZE 32768
#define IDS_KEY_UP 0
#define IDS_KEY_DOWN 1
#define IDS_KEY_REPEAT 2
#define IDS_KEY_RELEASE_ALL 3
#define IDS_MEDIA_DOWN 4
#define IDS_MEDIA_UP 5
#define TB_PORT             59321
#define TB_PKT_HELLO_RECEIVER   0x10
#define TB_PKT_DISPLAY_PROFILE  0x11
#define TB_PKT_CREATE_SESSION_ACK 0x12
#define TB_PKT_UI_LANGUAGE      0x13
#define TB_PKT_PARAM_SETS       0x20
#define TB_PKT_FRAME            0x21
#define TB_PKT_RAW_FRAME        0x22  /* uncompressed NV12 planes (raw passthrough) */
#define TB_PKT_AUDIO_FRAME      0x23
#define TB_PKT_HEARTBEAT        0x30
#define TB_PKT_TEARDOWN         0x31
#define TB_PKT_CURSOR           0x32
#define TB_PKT_INPUT_EVENT      0x33
#define TB_PKT_INPUT_CONTROL    0x34
/* Sender -> receiver JSON {"level":0..1}: the receiver's panel backlight. */
#define TB_PKT_BRIGHTNESS       0x35
#define TB_PKT_CLIPBOARD        0x36
#define TB_PKT_VOLUME           0x37
/* Display tweaks on the receiver's panel: JSON {"nightShift":bool,"trueTone":bool}.
 * Both are private CoreBrightness features, so the receiver reports whether it
 * can honour them in its display profile. The receiver sends the same packet
 * back whenever its state changes, with "brightness":0..1 added when it can
 * read its backlight, so the sender shows the panel's real values. */
#define TB_PKT_DISPLAY_TWEAKS   0x38
/* [action, key, modifiers]. Actions: up=0, down=1, repeat=2, release all=3
 * take a Mac virtual key code; media down=4, media up=5 take an NX_KEYTYPE
 * (volume, brightness, play) from the keyboard's media keys. */
#define TB_PKT_KEYBOARD_EVENT   0x39
/* Sender -> receiver JSON {"enabled":bool}: capture this Mac's microphone. */
#define TB_PKT_MIC_CONTROL      0x3A
/* Receiver -> sender: 48 kHz stereo signed 16-bit little-endian PCM. */
#define TB_PKT_MIC_FRAME        0x3B
/* A slice of a length-prefixed video packet. Negotiated in DISPLAY_PROFILE. */
#define TB_PKT_VIDEO_SLICE 0x3C
/* Sender -> receiver: the Mac's current cursor image, sent when it changes.
 * [u16 BE width px][u16 height px][u16 hot spot x px][u16 hot spot y px]
 * [u16 image pixels per CURSOR position unit x 100][width*height RGBA,
 * straight alpha]. CURSOR packets keep carrying the position; this only
 * replaces the drawing. */
#define TB_PKT_CURSOR_IMAGE     0x3D
/* Probe and acknowledgment payload: target packet type followed by BE32 stamp.
 * A negotiated sampled keyboard packet appends the same stamp to its three bytes. */
#define TB_PKT_PROBE            0x3E
#define TB_PKT_PROBE_ACK        0x3F
#include "LatencyProbe.h"
#define TB_PKT_TEST_DATA        0x40
/* BE32 sequence followed by the same PCM as AUDIO_FRAME. */
#define TB_PKT_SEQUENCED_AUDIO  0x41
/* Receiver requests a fresh random access frame when its decoder falls behind. */
#define TB_PKT_REQUEST_KEYFRAME 0x42
#define TB_PKT_CAMERA_CONTROL   0x43 /* Sender -> receiver: one byte, 0 or 1. */
#define TB_PKT_CAMERA_FRAME     0x44 /* Receiver -> sender: one 640x480 JPEG. */
#define TB_CAMERA_FRAME_MAX     98304u

/* The same packet is consumed by the sender's keyboard decoder self-test. */
static inline size_t ids_keyboard_packet(uint8_t packet[12], uint8_t action,
                                         uint8_t key, uint8_t modifiers, uint32_t stamp) {
    packet[0] = packet[1] = packet[2] = 0;
    packet[3] = stamp ? 8 : 4;
    packet[4] = TB_PKT_KEYBOARD_EVENT;
    packet[5] = action;
    packet[6] = key;
    packet[7] = modifiers;
    if (!stamp) return 8;
    packet[8] = (uint8_t)(stamp >> 24);
    packet[9] = (uint8_t)(stamp >> 16);
    packet[10] = (uint8_t)(stamp >> 8);
    packet[11] = (uint8_t)stamp;
    return 12;
}

#define TB_HDR_BYTES        5   /* 4 length + 1 type */

/* ---- Appliance records -------------------------------------------------
 * The Mac sender writes these and the Linux iMac's video worker reads them,
 * on the video and audio ports. Every field is big-endian. Each record has
 * one encoder and one decoder here, so its offsets are written once: the
 * Swift sender calls the encoder, the C worker calls the decoder, and a test
 * feeds one to the other.
 *
 * A record starts [8 bytes magic][BE32 size of this header]. The decoders
 * check those two and nothing else; what a value may be is the reader's rule. */

#define IDS_RECORD_OK 0
#define IDS_RECORD_MAGIC (-1) /* another record, or not iDisplay */
#define IDS_RECORD_SIZE (-2)  /* another version of this record */

static inline uint16_t ids_get16(const uint8_t *b) {
    return (uint16_t)(((uint16_t)b[0] << 8) | (uint16_t)b[1]);
}
static inline uint32_t ids_get32(const uint8_t *b) {
    return ((uint32_t)b[0] << 24) | ((uint32_t)b[1] << 16) | ((uint32_t)b[2] << 8) | (uint32_t)b[3];
}
static inline uint64_t ids_get64(const uint8_t *b) {
    return ((uint64_t)ids_get32(b) << 32) | (uint64_t)ids_get32(b + 4);
}
static inline void ids_put16(uint8_t *b, uint16_t v) {
    b[0] = (uint8_t)(v >> 8);
    b[1] = (uint8_t)v;
}
static inline void ids_put32(uint8_t *b, uint32_t v) {
    b[0] = (uint8_t)(v >> 24);
    b[1] = (uint8_t)(v >> 16);
    b[2] = (uint8_t)(v >> 8);
    b[3] = (uint8_t)v;
}
static inline void ids_put64(uint8_t *b, uint64_t v) {
    ids_put32(b, (uint32_t)(v >> 32));
    ids_put32(b + 4, (uint32_t)v);
}

/* The header size a record declares, for a diagnostic after IDS_RECORD_SIZE. */
static inline uint32_t ids_record_declared_size(const uint8_t *record) {
    return ids_get32(record + 8);
}

/* The two pixel layouts a frame header's fourcc can name. A session keeps the
 * layout of its first frame.
 *
 * YUVF (CoreVideo 'yuvf'), the default: full-range BT.709 4:2:2, 8 bits, two
 *   bytes a pixel as [Y0 Cb Y1 Cr] per pixel pair.
 * L10R (CoreVideo 'l10r'): RGB, 10 bits a channel, four bytes a pixel as one
 *   little-endian word with blue in bits 0-9, green in 10-19, red in 20-29;
 *   bits 30-31 are zero. The same layout as DRM_FORMAT_XRGB2101010, and twice
 *   the bytes of YUVF. */
#define IDS_FOURCC_YUVF 0x79757666u
#define IDS_FOURCC_L10R 0x6c313072u

/* After the cursor byte that follows IDS_CAP_MAGIC on the video port, a worker
 * that can show more than YUVF sends this magic and one byte of
 * IDS_FORMAT_* bits. A sender that reads it may send any layout named there;
 * a sender that does not read it keeps sending YUVF. */
#define IDS_FORMATS_MAGIC "IDSFMT01"
#define IDS_FORMATS_MESSAGE_SIZE 9u
#define IDS_FORMAT_L10R 0x01u

/* One video update: this header, then rect_count rects, then size_y + size_uv
 * bytes of pixels. rect_count 0 is a full frame; otherwise the pixels are the
 * rects' rows, in order. */
struct ids_frame_header {
    uint64_t frame_id;
    uint64_t pts_nanos;
    uint32_t width;
    uint32_t height;
    uint32_t fourcc;
    uint32_t plane_count;
    uint32_t stride_y;
    uint32_t stride_uv;
    uint32_t size_y;
    uint32_t size_uv;
    uint32_t rect_count;
};

static inline void ids_frame_header_encode(uint8_t out[IDS_FRAME_HEADER_SIZE],
                                           const struct ids_frame_header *h) {
    memcpy(out, IDS_FRAME_MAGIC, 8);
    ids_put32(out + 8, IDS_FRAME_HEADER_SIZE);
    ids_put64(out + 12, h->frame_id);
    ids_put64(out + 20, h->pts_nanos);
    ids_put32(out + 28, h->width);
    ids_put32(out + 32, h->height);
    ids_put32(out + 36, h->fourcc);
    ids_put32(out + 40, h->plane_count);
    ids_put32(out + 44, h->stride_y);
    ids_put32(out + 48, h->stride_uv);
    ids_put32(out + 52, h->size_y);
    ids_put32(out + 56, h->size_uv);
    ids_put32(out + 60, h->rect_count);
}

static inline int ids_frame_header_decode(const uint8_t in[IDS_FRAME_HEADER_SIZE],
                                          struct ids_frame_header *h) {
    if (memcmp(in, IDS_FRAME_MAGIC, 8) != 0) return IDS_RECORD_MAGIC;
    if (ids_get32(in + 8) != IDS_FRAME_HEADER_SIZE) return IDS_RECORD_SIZE;
    h->frame_id = ids_get64(in + 12);
    h->pts_nanos = ids_get64(in + 20);
    h->width = ids_get32(in + 28);
    h->height = ids_get32(in + 32);
    h->fourcc = ids_get32(in + 36);
    h->plane_count = ids_get32(in + 40);
    h->stride_y = ids_get32(in + 44);
    h->stride_uv = ids_get32(in + 48);
    h->size_y = ids_get32(in + 52);
    h->size_uv = ids_get32(in + 56);
    h->rect_count = ids_get32(in + 60);
    return IDS_RECORD_OK;
}

/* A changed rectangle in panel pixels, origin top-left. No magic. */
struct ids_rect {
    uint32_t x;
    uint32_t y;
    uint32_t width;
    uint32_t height;
};

static inline void ids_rect_encode(uint8_t out[IDS_RECT_SIZE], const struct ids_rect *r) {
    ids_put32(out, r->x);
    ids_put32(out + 4, r->y);
    ids_put32(out + 8, r->width);
    ids_put32(out + 12, r->height);
}

static inline void ids_rect_decode(const uint8_t in[IDS_RECT_SIZE], struct ids_rect *r) {
    r->x = ids_get32(in);
    r->y = ids_get32(in + 4);
    r->width = ids_get32(in + 8);
    r->height = ids_get32(in + 12);
}

/* One audio block: this header, then frame_count frames of PCM. */
struct ids_audio_header {
    uint64_t sequence;
    uint64_t pts_nanos;
    uint32_t frame_count;
    uint32_t sample_rate;
    uint16_t channels;
    uint16_t format; /* 1 is signed 16-bit little-endian */
};

static inline void ids_audio_header_encode(uint8_t out[IDS_AUDIO_HEADER_SIZE],
                                           const struct ids_audio_header *h) {
    memcpy(out, IDS_AUDIO_MAGIC, 8);
    ids_put32(out + 8, IDS_AUDIO_HEADER_SIZE);
    ids_put64(out + 12, h->sequence);
    ids_put64(out + 20, h->pts_nanos);
    ids_put32(out + 28, h->frame_count);
    ids_put32(out + 32, h->sample_rate);
    ids_put16(out + 36, h->channels);
    ids_put16(out + 38, h->format);
}

static inline int ids_audio_header_decode(const uint8_t in[IDS_AUDIO_HEADER_SIZE],
                                          struct ids_audio_header *h) {
    if (memcmp(in, IDS_AUDIO_MAGIC, 8) != 0) return IDS_RECORD_MAGIC;
    if (ids_get32(in + 8) != IDS_AUDIO_HEADER_SIZE) return IDS_RECORD_SIZE;
    h->sequence = ids_get64(in + 12);
    h->pts_nanos = ids_get64(in + 20);
    h->frame_count = ids_get32(in + 28);
    h->sample_rate = ids_get32(in + 32);
    h->channels = ids_get16(in + 36);
    h->format = ids_get16(in + 38);
    return IDS_RECORD_OK;
}

/* Between video updates the sender can write two short records on the video
 * port. Each fills the same IDS_FRAME_HEADER_SIZE bytes as a frame header, so
 * the worker reads one fixed block and tells the three apart by magic. Neither
 * carries a size field; the bytes after the fields are zero. */

/* Where the pointer is, in panel pixels. The worker hides the pointer when
 * visible is 0 or the position is off the panel. */
struct ids_cursor_record {
    uint32_t x;
    uint32_t y;
    uint8_t visible;
};

static inline void ids_cursor_record_encode(uint8_t out[IDS_FRAME_HEADER_SIZE],
                                            const struct ids_cursor_record *c) {
    memset(out, 0, IDS_FRAME_HEADER_SIZE);
    memcpy(out, IDS_CURSOR_MAGIC, 8);
    ids_put32(out + 8, c->x);
    ids_put32(out + 12, c->y);
    out[16] = c->visible ? 1 : 0;
}

static inline int ids_cursor_record_decode(const uint8_t in[IDS_FRAME_HEADER_SIZE],
                                           struct ids_cursor_record *c) {
    if (memcmp(in, IDS_CURSOR_MAGIC, 8) != 0) return IDS_RECORD_MAGIC;
    c->x = ids_get32(in + 8);
    c->y = ids_get32(in + 12);
    c->visible = in[16] ? 1 : 0;
    return IDS_RECORD_OK;
}

/* Why the sender ends the stream. The worker shows a sentence for each and
 * "Connection lost" for a stream that ends without this record. */
#define IDS_STOP_ASLEEP 1
#define IDS_STOP_STOPPED 2
#define IDS_STOP_QUIT 3
#define IDS_STOP_CAPTURE_FAILED 4
#define IDS_STOP_RESTARTING 5

static inline void ids_stop_record_encode(uint8_t out[IDS_FRAME_HEADER_SIZE],
                                          uint8_t reason) {
    memset(out, 0, IDS_FRAME_HEADER_SIZE);
    memcpy(out, IDS_STOP_MAGIC, 8);
    out[8] = reason;
}

static inline int ids_stop_record_decode(const uint8_t in[IDS_FRAME_HEADER_SIZE],
                                         uint8_t *reason) {
    if (memcmp(in, IDS_STOP_MAGIC, 8) != 0) return IDS_RECORD_MAGIC;
    *reason = in[8];
    return IDS_RECORD_OK;
}

/* The one record the worker writes back on the video port after its greeting:
 * a frame reached the panel. The sender turns it into screen-to-screen
 * latency on its own clock, so the two hosts never compare clocks:
 *
 *   on panel = time this record arrived - ack_delay_us
 *   latency  = on panel - the frame's pts_nanos
 *
 * present_us is the worker's share of that: from the last payload byte read
 * to the page flip. Both times stop at the vblank that starts scanning the
 * frame out, as the kernel stamps it. The worker writes without blocking and
 * drops the record when the socket is full, so a sender that never reads
 * costs it nothing. */
#define IDS_ACK_MAGIC "IDSACK01"
#define IDS_ACK_SIZE 32u

struct ids_frame_ack {
    uint64_t frame_id;
    uint32_t present_us;
    uint32_t ack_delay_us;
};

static inline void ids_frame_ack_encode(uint8_t out[IDS_ACK_SIZE],
                                        const struct ids_frame_ack *a) {
    memset(out, 0, IDS_ACK_SIZE);
    memcpy(out, IDS_ACK_MAGIC, 8);
    ids_put32(out + 8, IDS_ACK_SIZE);
    ids_put64(out + 12, a->frame_id);
    ids_put32(out + 20, a->present_us);
    ids_put32(out + 24, a->ack_delay_us);
}

static inline int ids_frame_ack_decode(const uint8_t in[IDS_ACK_SIZE],
                                       struct ids_frame_ack *a) {
    if (memcmp(in, IDS_ACK_MAGIC, 8) != 0) return IDS_RECORD_MAGIC;
    if (ids_get32(in + 8) != IDS_ACK_SIZE) return IDS_RECORD_SIZE;
    a->frame_id = ids_get64(in + 12);
    a->present_us = ids_get32(in + 20);
    a->ack_delay_us = ids_get32(in + 24);
    return IDS_RECORD_OK;
}

/* ---- Appliance control port ----------------------------------------------
 * The Mac sender and the iMac daemon exchange nine-byte messages: eight bytes
 * of magic and one value byte. The daemon answers every request it accepts
 * with the matching VALUE message. The daemon reads these magics from this
 * file at build time (apps/idisplay-imac/build.rs). */
#define IDS_CONTROL_MESSAGE_SIZE 9u
/* Value: 1 down, 2 up, 3 fine down, 4 fine up. Answer: BRIGHTNESS_VALUE. */
#define IDS_BRIGHTNESS_STEP_MAGIC "IDSBRT01"
/* Value: 0 to 64. Answer: BRIGHTNESS_VALUE. */
#define IDS_BRIGHTNESS_SET_MAGIC "IDSBRS01"
/* Value: 0. Answer: BRIGHTNESS_VALUE. */
#define IDS_BRIGHTNESS_QUERY_MAGIC "IDSBRQ01"
#define IDS_BRIGHTNESS_VALUE_MAGIC "IDSBRV01"
/* Value: 0 to 255. Answer: VOLUME_VALUE. */
#define IDS_VOLUME_SET_MAGIC "IDSVLS01"
#define IDS_VOLUME_VALUE_MAGIC "IDSVLR01"
/* Value: 0 or 1. Answer: MUTE_VALUE. */
#define IDS_MUTE_SET_MAGIC "IDSMTS01"
#define IDS_MUTE_VALUE_MAGIC "IDSMTR01"
/* Night Shift: the worker warms the picture. Value: 0 off, 1 on. Answer:
 * NIGHT_VALUE. A daemon older than these ends the client on the unknown magic. */
#define IDS_NIGHT_SET_MAGIC "IDSNTS01"
/* Value: 0. Answer: NIGHT_VALUE. */
#define IDS_NIGHT_QUERY_MAGIC "IDSNTQ01"
#define IDS_NIGHT_VALUE_MAGIC "IDSNTR01"

/* The daemon tells the video worker about the panel over one pipe, a byte at
 * a time: 0 to 64 is the brightness unit, these two are Night Shift. */
#define IDS_WORKER_NIGHT_OFF 128
#define IDS_WORKER_NIGHT_ON 129

#endif
