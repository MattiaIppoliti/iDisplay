#include "sender_messages.h"

#include "proto.h"

#include <stdlib.h>
#include <string.h>

static void extract_json_string_field(const uint8_t *payload,
                                      size_t len,
                                      const char *key,
                                      char *out,
                                      size_t out_size) {
    if (!out || out_size == 0) return;
    out[0] = '\0';
    if (!payload || !key) return;

    const char *text = (const char *)payload;
    const char *pos = strstr(text, key);
    if (!pos) return;

    pos = strchr(pos, ':');
    if (!pos) return;
    pos = strchr(pos, '"');
    if (!pos) return;
    pos++;

    size_t i = 0;
    while ((size_t)(pos - text) < len && *pos && *pos != '"' && i + 1 < out_size) {
        if (*pos == '\\' && (size_t)(pos - text + 1) < len && pos[1] != '\0') pos++;
        out[i++] = *pos++;
    }
    out[i] = '\0';
}

static int extract_json_int_field(const uint8_t *payload,
                                  size_t len,
                                  const char *key,
                                  int *out_value) {
    if (!payload || !key || !out_value) return 0;

    const char *text = (const char *)payload;
    const char *pos = strstr(text, key);
    if (!pos) return 0;

    pos = strchr(pos, ':');
    if (!pos) return 0;
    pos++;
    while ((size_t)(pos - text) < len && (*pos == ' ' || *pos == '\t')) pos++;
    if ((size_t)(pos - text) >= len) return 0;

    char *end = NULL;
    long value = strtol(pos, &end, 10);
    if (end == pos) return 0;
    *out_value = (int)value;
    return 1;
}

static int extract_json_bool_field(const uint8_t *payload,
                                   size_t len,
                                   const char *key,
                                   int *out_value) {
    if (!payload || !key || !out_value) return 0;

    const char *text = (const char *)payload;
    const char *pos = strstr(text, key);
    if (!pos) return 0;

    pos = strchr(pos, ':');
    if (!pos) return 0;
    pos++;
    while ((size_t)(pos - text) < len && (*pos == ' ' || *pos == '\t')) pos++;
    if ((size_t)(pos - text) >= len) return 0;

    if (strncmp(pos, "true", 4) == 0) {
        *out_value = 1;
        return 1;
    }
    if (strncmp(pos, "false", 5) == 0) {
        *out_value = 0;
        return 1;
    }
    return extract_json_int_field(payload, len, key, out_value);
}

static int extract_json_double_field(const uint8_t *payload,
                                     size_t len,
                                     const char *key,
                                     double *out_value) {
    if (!payload || !key || !out_value) return 0;

    const char *text = (const char *)payload;
    const char *pos = strstr(text, key);
    if (!pos) return 0;

    pos = strchr(pos, ':');
    if (!pos) return 0;
    pos++;
    while ((size_t)(pos - text) < len && (*pos == ' ' || *pos == '\t')) pos++;
    if ((size_t)(pos - text) >= len) return 0;

    char *end = NULL;
    double value = strtod(pos, &end);
    if (end == pos) return 0;
    *out_value = value;
    return 1;
}

static uint32_t read_be32(const uint8_t *p) {
    return ((uint32_t)p[0] << 24) | ((uint32_t)p[1] << 16) | ((uint32_t)p[2] << 8) | (uint32_t)p[3];
}

static int read_be16(const uint8_t *p) {
    return (p[0] << 8) | p[1];
}

void tb_hello_parse(const uint8_t *payload, size_t len, struct tb_hello *out) {
    memset(out, 0, sizeof(*out));
    extract_json_string_field(payload, len, "\"senderName\"", out->sender_name, sizeof(out->sender_name));
    extract_json_string_field(payload, len, "\"uiLanguage\"", out->ui_language, sizeof(out->ui_language));
    extract_json_string_field(payload, len, "\"capturePreset\"", out->capture_preset, sizeof(out->capture_preset));
    extract_json_string_field(payload, len, "\"captureSource\"", out->capture_source, sizeof(out->capture_source));
    extract_json_string_field(payload, len, "\"codec\"", out->codec, sizeof(out->codec));
    (void)extract_json_int_field(payload, len, "\"captureWidth\"", &out->capture_width);
    (void)extract_json_int_field(payload, len, "\"captureHeight\"", &out->capture_height);
    int value = 0;
    out->has_supports_probes = extract_json_bool_field(payload, len, "\"supportsProbes\"", &value);
    out->supports_probes = out->has_supports_probes && value;
    value = 0;
    (void)extract_json_bool_field(payload, len, "\"supportsKeyframeRequest\"", &value);
    out->supports_keyframe_request = value != 0;
}

void tb_ui_language_parse(const uint8_t *payload, size_t len, char *language, size_t size) {
    extract_json_string_field(payload, len, "\"uiLanguage\"", language, size);
}

void tb_cursor_parse(const uint8_t *payload, size_t len, struct tb_cursor *out) {
    memset(out, 0, sizeof(*out));
    (void)extract_json_int_field(payload, len, "\"x\"", &out->x);
    (void)extract_json_int_field(payload, len, "\"y\"", &out->y);
    (void)extract_json_int_field(payload, len, "\"width\"", &out->width);
    (void)extract_json_int_field(payload, len, "\"height\"", &out->height);
    (void)extract_json_bool_field(payload, len, "\"visible\"", &out->visible);
    (void)extract_json_int_field(payload, len, "\"type\"", &out->type);
    (void)extract_json_bool_field(payload, len, "\"large\"", &out->large);
}

int tb_cursor_image_parse(const uint8_t *payload, size_t len, struct tb_cursor_image *out) {
    if (len < 10) return 0;
    const int w = read_be16(payload);
    const int h = read_be16(payload + 2);
    if (w <= 0 || h <= 0 || w > 1024 || h > 1024 || len != 10 + (size_t)w * (size_t)h * 4) return 0;
    out->width = w;
    out->height = h;
    out->hot_x = read_be16(payload + 4);
    out->hot_y = read_be16(payload + 6);
    out->pixels_per_point_x100 = read_be16(payload + 8);
    out->rgba = payload + 10;
    return 1;
}

int tb_raw_frame_parse(const uint8_t *payload, size_t len, struct tb_raw_frame *out) {
    if (len < 17) return 0;
    if (payload[0] != 1) return 0; /* only NV12 is supported */
    const uint32_t w = read_be32(payload + 1);
    const uint32_t h = read_be32(payload + 5);
    const uint32_t ys = read_be32(payload + 9);
    const uint32_t us = read_be32(payload + 13);
    /* Keep malformed peer data from turning into oversized stride arithmetic or
     * an out-of-bounds render. TargetBridge RAW is intentionally limited to
     * practical 4:2:0 display sizes and the protocol packet cap. */
    if (w == 0 || h == 0 || (w & 1) || (h & 1) ||
        w > 8192 || h > 8192 || ys < w || us < w ||
        ys > 16384 || us > 16384) return 0;
    const size_t y_size = (size_t)ys * h;
    const size_t uv_size = (size_t)us * (h / 2);
    const size_t payload_size = len - 17;
    if (y_size > payload_size || uv_size > payload_size - y_size) return 0;
    out->width = w;
    out->height = h;
    out->y_stride = ys;
    out->uv_stride = us;
    out->y = payload + 17;
    out->uv = out->y + y_size;
    return 1;
}

int tb_probe_parse(const uint8_t *payload, size_t len, struct tb_probe *out) {
    if (len != 5) return 0;
    out->target = payload[0];
    out->stamp = read_be32(payload + 1);
    return 1;
}

int tb_pcm_parse(uint8_t type, const uint8_t *payload, size_t len, struct tb_pcm *out) {
    if (!len || len % 4 != 0) return 0;
    out->sequenced = type == TB_PKT_SEQUENCED_AUDIO;
    out->sequence = 0;
    if (out->sequenced) {
        if (len <= 4) return -1;
        out->sequence = read_be32(payload);
        payload += 4;
        len -= 4;
    }
    out->frames = payload;
    out->frame_count = len / 4;
    return 1;
}

double tb_level_parse(const uint8_t *payload, size_t len) {
    double level = 1.0;
    (void)extract_json_double_field(payload, len, "\"level\"", &level);
    return level;
}

void tb_display_tweaks_parse(const uint8_t *payload, size_t len, struct tb_display_tweaks *out) {
    memset(out, 0, sizeof(*out));
    out->has_night_shift = extract_json_bool_field(payload, len, "\"nightShift\"", &out->night_shift);
    out->has_true_tone = extract_json_bool_field(payload, len, "\"trueTone\"", &out->true_tone);
}

int tb_input_control_keyboard_only(const uint8_t *payload, size_t len) {
    char mode[32];
    extract_json_string_field(payload, len, "\"mode\"", mode, sizeof(mode));
    return strcmp(mode, "keyboardOnly") == 0;
}

int tb_camera_control_enabled(const uint8_t *payload, size_t len) {
    return len == 1 && payload[0] == 1;
}

int tb_mic_control_parse(const uint8_t *payload, size_t len, int *enabled) {
    int value = 0;
    if (!extract_json_bool_field(payload, len, "\"enabled\"", &value)) return 0;
    *enabled = value;
    return 1;
}

void tb_teardown_parse(const uint8_t *payload, size_t len, char *reason, size_t size) {
    extract_json_string_field(payload, len, "\"reason\"", reason, size);
}
