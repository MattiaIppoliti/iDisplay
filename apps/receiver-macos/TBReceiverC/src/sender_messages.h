/* sender_messages.h: the layout of each message the sender sends, decoded
 * into plain structs. Nothing here has an effect; main.c decides what a
 * message does.
 *
 * Every payload must be followed by a readable NUL at payload[len]. The packet
 * parser (net.c) and the reader's queue (link_reader.c) both guarantee it, and
 * the JSON reads below rely on it to stay inside the packet.
 *
 * The JSON messages are the sender's own flat objects, read by key search.
 * This is not a general JSON parser. All functions are reentrant. */

#ifndef TB_SENDER_MESSAGES_H
#define TB_SENDER_MESSAGES_H

#include <stddef.h>
#include <stdint.h>

/* HELLO_RECEIVER. Absent strings are empty and absent numbers are 0. */
struct tb_hello {
    char sender_name[128];
    char ui_language[16];
    char capture_preset[64];
    char capture_source[64];
    char codec[64];
    int  capture_width, capture_height;
    /* Older senders do not say; the caller then keeps what it had. */
    int  has_supports_probes, supports_probes;
    int  supports_keyframe_request;
};
void tb_hello_parse(const uint8_t *payload, size_t len, struct tb_hello *out);

/* UI_LANGUAGE. Empty when absent. */
void tb_ui_language_parse(const uint8_t *payload, size_t len, char *language, size_t size);

/* CURSOR: position in source-frame coordinates. Absent fields are 0. */
struct tb_cursor { int x, y, width, height, visible, type, large; };
void tb_cursor_parse(const uint8_t *payload, size_t len, struct tb_cursor *out);

/* CURSOR_IMAGE: five BE16 fields, then width * height straight-alpha RGBA.
 * Returns 1 for an image of 1..1024 pixels a side whose length matches; rgba
 * points into the payload. */
struct tb_cursor_image {
    const uint8_t *rgba;
    int width, height, hot_x, hot_y, pixels_per_point_x100;
};
int tb_cursor_image_parse(const uint8_t *payload, size_t len, struct tb_cursor_image *out);

/* RAW_FRAME: [format 1 = NV12][BE32 width][height][y stride][uv stride], then
 * the Y plane and the interleaved CbCr plane. Returns 1 only when both planes
 * lie inside the payload: even sides up to 8192, strides from the width up to
 * 16384. The plane pointers point into the payload. */
struct tb_raw_frame {
    const uint8_t *y, *uv;
    uint32_t width, height, y_stride, uv_stride;
};
int tb_raw_frame_parse(const uint8_t *payload, size_t len, struct tb_raw_frame *out);

/* PROBE and PROBE_ACK: [packet type the stamp belongs to][BE32 stamp].
 * Returns 1 when the payload is exactly that. */
struct tb_probe { uint8_t target; uint32_t stamp; };
int tb_probe_parse(const uint8_t *payload, size_t len, struct tb_probe *out);

/* AUDIO_FRAME and SEQUENCED_AUDIO: stereo signed 16-bit frames, behind a BE32
 * sequence for the sequenced type. Returns 1 with the PCM, 0 for an empty or
 * ragged payload the caller should skip, and -1 for a sequence without PCM,
 * which only a broken sender produces. */
struct tb_pcm {
    const uint8_t *frames;
    size_t frame_count;
    int sequenced;
    uint32_t sequence;
};
int tb_pcm_parse(uint8_t type, const uint8_t *payload, size_t len, struct tb_pcm *out);

/* BRIGHTNESS and VOLUME: {"level": 0..1}. A missing level means 1. */
double tb_level_parse(const uint8_t *payload, size_t len);

/* DISPLAY_TWEAKS: either field may be absent, so the sender can change one
 * without disturbing the other. */
struct tb_display_tweaks { int has_night_shift, night_shift, has_true_tone, true_tone; };
void tb_display_tweaks_parse(const uint8_t *payload, size_t len, struct tb_display_tweaks *out);

/* INPUT_CONTROL: 1 for {"mode":"keyboardOnly"}, 0 for anything else. */
int tb_input_control_keyboard_only(const uint8_t *payload, size_t len);

/* CAMERA_CONTROL: one byte, 1 turns the camera on. */
int tb_camera_control_enabled(const uint8_t *payload, size_t len);

/* MIC_CONTROL: returns 1 and sets *enabled when the message says either way. */
int tb_mic_control_parse(const uint8_t *payload, size_t len, int *enabled);

/* TEARDOWN: the reason key, empty when absent. */
void tb_teardown_parse(const uint8_t *payload, size_t len, char *reason, size_t size);

#endif
