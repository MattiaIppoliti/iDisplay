#include "sender_messages.h"
#include "proto.h"

#include <stdio.h>
#include <string.h>

static int checks;
static int failures;

#define CHECK(condition) do { \
    checks++; \
    if (!(condition)) { \
        failures++; \
        fprintf(stderr, "FAIL %s:%d: %s\n", __FILE__, __LINE__, #condition); \
    } \
} while (0)

/* String literals carry the NUL the decoders require after the payload. */
#define JSON(text) (const uint8_t *)(text), strlen(text)

static void put_be32(uint8_t *dst, uint32_t value) {
    dst[0] = (uint8_t)(value >> 24);
    dst[1] = (uint8_t)(value >> 16);
    dst[2] = (uint8_t)(value >> 8);
    dst[3] = (uint8_t)value;
}

static void test_hello(void) {
    struct tb_hello hello;
    /* What the iDisplay helper sends, keys sorted. */
    tb_hello_parse(JSON("{\"captureHeight\":2880,\"capturePreset\":\"iDisplay\",\"captureSource\":\"extended\","
                        "\"captureWidth\":5120,\"codec\":\"hevc\",\"senderName\":\"Tia's \\\"Mac\\\"\","
                        "\"supportsKeyframeRequest\":true,\"supportsProbes\":true,\"uiLanguage\":\"it\"}"),
                   &hello);
    CHECK(strcmp(hello.sender_name, "Tia's \"Mac\"") == 0);
    CHECK(strcmp(hello.ui_language, "it") == 0);
    CHECK(strcmp(hello.capture_preset, "iDisplay") == 0);
    CHECK(strcmp(hello.capture_source, "extended") == 0);
    CHECK(strcmp(hello.codec, "hevc") == 0);
    CHECK(hello.capture_width == 5120 && hello.capture_height == 2880);
    CHECK(hello.has_supports_probes && hello.supports_probes == 1);
    CHECK(hello.supports_keyframe_request == 1);

    /* An older sender: nothing optional. */
    tb_hello_parse(JSON("{\"senderName\":\"Mac\"}"), &hello);
    CHECK(strcmp(hello.sender_name, "Mac") == 0);
    CHECK(hello.ui_language[0] == '\0' && hello.capture_preset[0] == '\0' &&
          hello.capture_source[0] == '\0' && hello.codec[0] == '\0');
    CHECK(hello.capture_width == 0 && hello.capture_height == 0);
    CHECK(!hello.has_supports_probes && hello.supports_probes == 0);
    CHECK(hello.supports_keyframe_request == 0);

    tb_hello_parse(JSON("{\"supportsProbes\":false,\"supportsKeyframeRequest\": 1}"), &hello);
    CHECK(hello.has_supports_probes && hello.supports_probes == 0);
    CHECK(hello.supports_keyframe_request == 1);
    CHECK(hello.sender_name[0] == '\0');

    /* A name longer than the field is cut, not overrun. */
    char json[512] = "{\"senderName\":\"";
    memset(json + strlen(json), 'n', 300);
    strcat(json, "\"}");
    tb_hello_parse(JSON(json), &hello);
    CHECK(strlen(hello.sender_name) == sizeof(hello.sender_name) - 1);

    tb_hello_parse(JSON(""), &hello);
    CHECK(hello.sender_name[0] == '\0' && !hello.has_supports_probes);
}

static void test_small_json_messages(void) {
    char language[16] = "xx";
    tb_ui_language_parse(JSON("{\"uiLanguage\":\"de\"}"), language, sizeof(language));
    CHECK(strcmp(language, "de") == 0);
    tb_ui_language_parse(JSON("{}"), language, sizeof(language));
    CHECK(language[0] == '\0');

    struct tb_cursor cursor;
    tb_cursor_parse(JSON("{\"height\":2880,\"large\":false,\"type\":3,\"visible\":true,\"width\":5120,\"x\":-12,\"y\":77}"), &cursor);
    CHECK(cursor.x == -12 && cursor.y == 77 && cursor.width == 5120 && cursor.height == 2880);
    CHECK(cursor.visible == 1 && cursor.type == 3 && cursor.large == 0);
    tb_cursor_parse(JSON("{}"), &cursor);
    CHECK(cursor.x == 0 && cursor.y == 0 && cursor.width == 0 && cursor.height == 0 &&
          cursor.visible == 0 && cursor.type == 0 && cursor.large == 0);

    /* Brightness and volume share one shape; a missing level means full. */
    CHECK(tb_level_parse(JSON("{\"level\":0.25}")) == 0.25);
    CHECK(tb_level_parse(JSON("{\"level\": 0}")) == 0.0);
    CHECK(tb_level_parse(JSON("{}")) == 1.0);

    struct tb_display_tweaks tweaks;
    tb_display_tweaks_parse(JSON("{\"nightShift\":true,\"trueTone\":false}"), &tweaks);
    CHECK(tweaks.has_night_shift && tweaks.night_shift == 1 && tweaks.has_true_tone && tweaks.true_tone == 0);
    /* The sender may change one without mentioning the other. */
    tb_display_tweaks_parse(JSON("{\"trueTone\":true}"), &tweaks);
    CHECK(!tweaks.has_night_shift && tweaks.has_true_tone && tweaks.true_tone == 1);

    CHECK(tb_input_control_keyboard_only(JSON("{\"mode\":\"keyboardOnly\"}")) == 1);
    CHECK(tb_input_control_keyboard_only(JSON("{\"mode\":\"off\"}")) == 0);
    CHECK(tb_input_control_keyboard_only(JSON("{\"mode\":\"receiverMaster\"}")) == 0);
    CHECK(tb_input_control_keyboard_only(JSON("{}")) == 0);

    int enabled = -1;
    CHECK(tb_mic_control_parse(JSON("{\"enabled\":true}"), &enabled) == 1 && enabled == 1);
    CHECK(tb_mic_control_parse(JSON("{\"enabled\":false}"), &enabled) == 1 && enabled == 0);
    enabled = -1;
    CHECK(tb_mic_control_parse(JSON("{}"), &enabled) == 0 && enabled == -1);

    char reason[32] = "xx";
    tb_teardown_parse(JSON("{\"reason\":\"asleep\"}"), reason, sizeof(reason));
    CHECK(strcmp(reason, "asleep") == 0);
    tb_teardown_parse(JSON("{\"reason\":\"\"}"), reason, sizeof(reason));
    CHECK(reason[0] == '\0');
    tb_teardown_parse(JSON("{}"), reason, sizeof(reason));
    CHECK(reason[0] == '\0');
}

static void test_binary_control(void) {
    const uint8_t on[] = {1, 0}, off[] = {0, 0}, other[] = {2, 0}, two[] = {1, 1, 0};
    CHECK(tb_camera_control_enabled(on, 1) == 1);
    CHECK(tb_camera_control_enabled(off, 1) == 0);
    CHECK(tb_camera_control_enabled(other, 1) == 0);
    CHECK(tb_camera_control_enabled(two, 2) == 0);
    CHECK(tb_camera_control_enabled(on, 0) == 0);

    struct tb_probe probe;
    const uint8_t stamped[] = {TB_PKT_FRAME, 0x01, 0x02, 0x03, 0x04, 0};
    CHECK(tb_probe_parse(stamped, 5, &probe) == 1 && probe.target == 0x21 && probe.stamp == 0x01020304u);
    CHECK(tb_probe_parse(stamped, 4, &probe) == 0);
    CHECK(tb_probe_parse(stamped, 6, &probe) == 0);
}

static void test_cursor_image(void) {
    /* 2 x 1 pixels, hot spot (1, 0), 200 image pixels per hundred position units. */
    uint8_t image[10 + 8 + 1] = {0, 2, 0, 1, 0, 1, 0, 0, 0, 200,
                                 10, 20, 30, 40, 50, 60, 70, 80, 0};
    struct tb_cursor_image cursor;
    CHECK(tb_cursor_image_parse(image, 18, &cursor) == 1);
    CHECK(cursor.width == 2 && cursor.height == 1 && cursor.hot_x == 1 && cursor.hot_y == 0);
    CHECK(cursor.pixels_per_point_x100 == 200 && cursor.rgba == image + 10 && cursor.rgba[4] == 50);

    CHECK(tb_cursor_image_parse(image, 17, &cursor) == 0); /* one byte short */
    CHECK(tb_cursor_image_parse(image, 9, &cursor) == 0);
    image[1] = 0;
    CHECK(tb_cursor_image_parse(image, 10, &cursor) == 0); /* zero width */
    image[0] = 0x04; image[1] = 0x01;                      /* 1025 wide */
    CHECK(tb_cursor_image_parse(image, 18, &cursor) == 0);
}

static size_t raw_frame(uint8_t *out, uint8_t format, uint32_t w, uint32_t h, uint32_t ys, uint32_t us) {
    out[0] = format;
    put_be32(out + 1, w);
    put_be32(out + 5, h);
    put_be32(out + 9, ys);
    put_be32(out + 13, us);
    return 17;
}

static void test_raw_frame(void) {
    static uint8_t packet[17 + 64];
    struct tb_raw_frame frame;

    /* 4 x 2 NV12 with a padded luma stride: 6 * 2 luma bytes, 4 * 1 chroma. */
    size_t header = raw_frame(packet, 1, 4, 2, 6, 4);
    CHECK(tb_raw_frame_parse(packet, header + 16, &frame) == 1);
    CHECK(frame.width == 4 && frame.height == 2 && frame.y_stride == 6 && frame.uv_stride == 4);
    CHECK(frame.y == packet + 17 && frame.uv == packet + 17 + 12);

    /* Planes that do not fit the payload must never reach the renderer. */
    CHECK(tb_raw_frame_parse(packet, header + 15, &frame) == 0);
    CHECK(tb_raw_frame_parse(packet, header + 11, &frame) == 0);
    CHECK(tb_raw_frame_parse(packet, 16, &frame) == 0);

    raw_frame(packet, 2, 4, 2, 6, 4);
    CHECK(tb_raw_frame_parse(packet, header + 16, &frame) == 0); /* not NV12 */
    raw_frame(packet, 1, 3, 2, 6, 4);
    CHECK(tb_raw_frame_parse(packet, header + 16, &frame) == 0); /* odd width */
    raw_frame(packet, 1, 4, 3, 6, 4);
    CHECK(tb_raw_frame_parse(packet, header + 64, &frame) == 0); /* odd height */
    raw_frame(packet, 1, 0, 2, 6, 4);
    CHECK(tb_raw_frame_parse(packet, header + 16, &frame) == 0);
    raw_frame(packet, 1, 4, 2, 3, 4);
    CHECK(tb_raw_frame_parse(packet, header + 16, &frame) == 0); /* stride below width */
    raw_frame(packet, 1, 4, 2, 6, 3);
    CHECK(tb_raw_frame_parse(packet, header + 16, &frame) == 0);
    raw_frame(packet, 1, 8194, 2, 8194, 8194);
    CHECK(tb_raw_frame_parse(packet, header + 64, &frame) == 0); /* above 8192 */
    raw_frame(packet, 1, 4, 2, 16386, 4);
    CHECK(tb_raw_frame_parse(packet, header + 64, &frame) == 0); /* stride above 16384 */
    /* Sizes whose product would wrap 32 bits are rejected by the limits. */
    raw_frame(packet, 1, 0xFFFFFFFEu, 0xFFFFFFFEu, 0xFFFFFFFEu, 0xFFFFFFFEu);
    CHECK(tb_raw_frame_parse(packet, header + 64, &frame) == 0);
}

static void test_pcm(void) {
    static const uint8_t plain[9] = {1, 2, 3, 4, 5, 6, 7, 8, 0};
    struct tb_pcm pcm;
    CHECK(tb_pcm_parse(TB_PKT_AUDIO_FRAME, plain, 8, &pcm) == 1);
    CHECK(!pcm.sequenced && pcm.frames == plain && pcm.frame_count == 2);

    /* Sequenced audio: BE32 sequence, then the same PCM. */
    static const uint8_t sequenced[13] = {0, 0, 1, 2, 9, 9, 9, 9, 8, 8, 8, 8, 0};
    CHECK(tb_pcm_parse(TB_PKT_SEQUENCED_AUDIO, sequenced, 12, &pcm) == 1);
    CHECK(pcm.sequenced && pcm.sequence == 258 && pcm.frames == sequenced + 4 && pcm.frame_count == 2);

    /* A sequence with no audio behind it is a broken sender. */
    CHECK(tb_pcm_parse(TB_PKT_SEQUENCED_AUDIO, sequenced, 4, &pcm) == -1);
    /* Empty or ragged PCM is skipped without ending the session. */
    CHECK(tb_pcm_parse(TB_PKT_AUDIO_FRAME, plain, 0, &pcm) == 0);
    CHECK(tb_pcm_parse(TB_PKT_AUDIO_FRAME, plain, 6, &pcm) == 0);
    CHECK(tb_pcm_parse(TB_PKT_SEQUENCED_AUDIO, sequenced, 10, &pcm) == 0);
}

/* A missing payload reads as an empty message, never as whatever the
 * caller's buffer held. */
static void test_missing_payload(void) {
    char language[16];
    memset(language, 'x', sizeof(language));
    tb_ui_language_parse(NULL, 0, language, sizeof(language));
    CHECK(language[0] == '\0');
    CHECK(tb_input_control_keyboard_only(NULL, 0) == 0);
}

int main(void) {
    test_missing_payload();
    test_hello();
    test_small_json_messages();
    test_binary_control();
    test_cursor_image();
    test_raw_frame();
    test_pcm();
    if (failures) {
        fprintf(stderr, "sender message tests: %d checks, %d failures\n", checks, failures);
        return 1;
    }
    printf("sender message tests: %d checks, 0 failures\n", checks);
    return 0;
}
