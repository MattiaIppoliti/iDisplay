/* Checks of imac5k-core.h. They run in two places: inside the worker's
 * --self-test on the iMac, and as `make host-test` on any machine with a C
 * compiler. Rejection cases print the diagnostics the live path would. */

#include "imac5k-core.h"

#define CORE_CHECK(condition)                                             \
    do {                                                                  \
        if (!(condition)) {                                               \
            fprintf(stderr, "self-test failed at %s:%d: %s\n",            \
                    __FILE__, __LINE__, #condition);                      \
            return 1;                                                     \
        }                                                                 \
    } while (0)

/* One known record of each kind, written out independently of IDisplayWire.h
 * (Python's struct.pack with the documented layout). The Mac sender's tests
 * expect the same arrays from its encoders (IDisplayCaptureTests.swift and
 * ApplianceAudioRecordTests.swift), so a layout change on either side fails
 * one of the two. */
static const uint8_t GOLDEN_DELTA_HEADER[FRAME_HEADER_SIZE] = {
    0x49, 0x44, 0x53, 0x35, 0x4b, 0x30, 0x30, 0x32,
    0x00, 0x00, 0x00, 0x40, 0x01, 0x02, 0x03, 0x04,
    0x05, 0x06, 0x07, 0x08, 0x11, 0x12, 0x13, 0x14,
    0x15, 0x16, 0x17, 0x18, 0x00, 0x00, 0x14, 0x00,
    0x00, 0x00, 0x0b, 0x40, 0x79, 0x75, 0x76, 0x66,
    0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x28, 0x00,
    0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x01, 0x10,
    0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x02,
};

static const uint8_t GOLDEN_RECT[FRAME_RECT_DESCRIPTOR_SIZE] = {
    0x00, 0x00, 0x13, 0xfc, 0x00, 0x00, 0x0b, 0x3e,
    0x00, 0x00, 0x00, 0x04, 0x00, 0x00, 0x00, 0x02,
};

static const uint8_t GOLDEN_AUDIO_HEADER[AUDIO_HEADER_SIZE] = {
    0x49, 0x44, 0x53, 0x41, 0x55, 0x44, 0x30, 0x32,
    0x00, 0x00, 0x00, 0x28, 0x00, 0x00, 0x00, 0x00,
    0x00, 0x00, 0x00, 0x07, 0x00, 0x00, 0x00, 0x00,
    0x07, 0x5b, 0xcd, 0x15, 0x00, 0x00, 0x00, 0x80,
    0x00, 0x00, 0xbb, 0x80, 0x00, 0x02, 0x00, 0x01,
};

/* x 5119, y 2879, visible. The rest of the block is zero. */
static const uint8_t GOLDEN_CURSOR[FRAME_HEADER_SIZE] = {
    0x49, 0x44, 0x53, 0x43, 0x55, 0x52, 0x30, 0x31,
    0x00, 0x00, 0x13, 0xff, 0x00, 0x00, 0x0b, 0x3f,
    0x01,
};

/* Frame 0x0102030405060708 on the panel 20000 us after its last byte, the
 * record written 500 us after that. */
static const uint8_t GOLDEN_ACK[IDS_ACK_SIZE] = {
    0x49, 0x44, 0x53, 0x41, 0x43, 0x4b, 0x30, 0x31,
    0x00, 0x00, 0x00, 0x20, 0x01, 0x02, 0x03, 0x04,
    0x05, 0x06, 0x07, 0x08, 0x00, 0x00, 0x4e, 0x20,
    0x00, 0x00, 0x01, 0xf4,
};

/* Reason 4, the capture failed. */
static const uint8_t GOLDEN_STOP[FRAME_HEADER_SIZE] = {
    0x49, 0x44, 0x53, 0x45, 0x4e, 0x44, 0x30, 0x31,
    0x04,
};

static void encode_test_header(uint8_t bytes[FRAME_HEADER_SIZE],
                               uint64_t frame_id,
                               uint32_t size_y,
                               uint32_t rect_count)
{
    const struct ids_frame_header header = {
        .frame_id = frame_id,
        .pts_nanos = 1000000000ULL + frame_id,
        .width = IDISPLAY_WIDTH,
        .height = IDISPLAY_HEIGHT,
        .fourcc = FRAME_FOURCC_YUVF,
        .plane_count = 1u,
        .stride_y = FRAME_YUV422_STRIDE,
        .size_y = size_y,
        .rect_count = rect_count,
    };
    ids_frame_header_encode(bytes, &header);
}

static void encode_test_rect(uint8_t *bytes, uint32_t x, uint32_t y,
                             uint32_t width, uint32_t height)
{
    const struct ids_rect rect = {x, y, width, height};
    ids_rect_encode(bytes, &rect);
}

static struct damage_set test_damage(uint32_t x, uint32_t y,
                                     uint32_t width, uint32_t height)
{
    struct damage_set damage = {0};
    damage.rect_count = 1u;
    damage.rects[0] = (struct ids_rect){x, y, width, height};
    return damage;
}

static int test_golden_records(void)
{
    struct ids_frame_header header;
    CORE_CHECK(parse_frame_header(GOLDEN_DELTA_HEADER, &header) == 0);
    CORE_CHECK(header.frame_id == 0x0102030405060708ULL);
    CORE_CHECK(header.pts_nanos == 0x1112131415161718ULL);
    CORE_CHECK(header.width == 5120u && header.height == 2880u);
    CORE_CHECK(header.fourcc == 0x79757666u && header.plane_count == 1u);
    CORE_CHECK(header.stride_y == 10240u && header.stride_uv == 0u);
    CORE_CHECK(header.size_y == 272u && header.size_uv == 0u);
    CORE_CHECK(header.rect_count == 2u);

    uint8_t bytes[FRAME_HEADER_SIZE];
    memset(bytes, 0xee, sizeof(bytes));
    ids_frame_header_encode(bytes, &header);
    CORE_CHECK(memcmp(bytes, GOLDEN_DELTA_HEADER, sizeof(bytes)) == 0);

    struct ids_rect rect;
    ids_rect_decode(GOLDEN_RECT, &rect);
    CORE_CHECK(rect.x == 5116u && rect.y == 2878u &&
               rect.width == 4u && rect.height == 2u);
    uint8_t rect_bytes[FRAME_RECT_DESCRIPTOR_SIZE];
    ids_rect_encode(rect_bytes, &rect);
    CORE_CHECK(memcmp(rect_bytes, GOLDEN_RECT, sizeof(rect_bytes)) == 0);

    struct ids_audio_header audio = {0};
    CORE_CHECK(parse_audio_header(GOLDEN_AUDIO_HEADER, &audio) == 0);
    CORE_CHECK(audio.sequence == 7u && audio.pts_nanos == 123456789u);
    CORE_CHECK(audio.frame_count == 128u && audio.sample_rate == 48000u);
    CORE_CHECK(audio.channels == 2u && audio.format == 1u);
    uint8_t audio_bytes[AUDIO_HEADER_SIZE];
    memset(audio_bytes, 0xee, sizeof(audio_bytes));
    ids_audio_header_encode(audio_bytes, &audio);
    CORE_CHECK(memcmp(audio_bytes, GOLDEN_AUDIO_HEADER,
                      sizeof(audio_bytes)) == 0);

    struct ids_cursor_record cursor = {0};
    CORE_CHECK(ids_cursor_record_decode(GOLDEN_CURSOR, &cursor) ==
               IDS_RECORD_OK);
    CORE_CHECK(cursor.x == 5119u && cursor.y == 2879u && cursor.visible == 1u);
    memset(bytes, 0xee, sizeof(bytes));
    ids_cursor_record_encode(bytes, &cursor);
    CORE_CHECK(memcmp(bytes, GOLDEN_CURSOR, sizeof(bytes)) == 0);

    uint8_t reason = 0u;
    CORE_CHECK(ids_stop_record_decode(GOLDEN_STOP, &reason) == IDS_RECORD_OK);
    CORE_CHECK(reason == 4u);
    memset(bytes, 0xee, sizeof(bytes));
    ids_stop_record_encode(bytes, reason);
    CORE_CHECK(memcmp(bytes, GOLDEN_STOP, sizeof(bytes)) == 0);

    /* The worker reads one block and asks each decoder in turn. */
    CORE_CHECK(ids_stop_record_decode(GOLDEN_CURSOR, &reason) ==
               IDS_RECORD_MAGIC);
    CORE_CHECK(ids_cursor_record_decode(GOLDEN_STOP, &cursor) ==
               IDS_RECORD_MAGIC);
    CORE_CHECK(ids_cursor_record_decode(GOLDEN_DELTA_HEADER, &cursor) ==
               IDS_RECORD_MAGIC);
    CORE_CHECK(ids_frame_header_decode(GOLDEN_STOP, &header) ==
               IDS_RECORD_MAGIC);
    return 0;
}

static int test_frame_records(void)
{
    uint8_t raw[FRAME_HEADER_SIZE];
    struct ids_frame_header header;

    encode_test_header(raw, 7u, FRAME_YUV422_BYTES, 0u);
    CORE_CHECK(parse_frame_header(raw, &header) == 0);
    CORE_CHECK(header.frame_id == 7u);
    CORE_CHECK(header.pts_nanos == 1000000007ULL);
    CORE_CHECK(header.size_y == FRAME_YUV422_BYTES);
    CORE_CHECK(header.rect_count == 0u);

    puts("self-test: the next rejections are expected");
    raw[0] = 'X';
    CORE_CHECK(parse_frame_header(raw, &header) != 0);
    encode_test_header(raw, 0u, FRAME_YUV422_BYTES, 0u);
    ids_put32(raw + 8, 48u);
    CORE_CHECK(parse_frame_header(raw, &header) != 0);
    encode_test_header(raw, 0u, FRAME_YUV422_BYTES, 0u);
    ids_put32(raw + 28, 2560u);
    CORE_CHECK(parse_frame_header(raw, &header) != 0);
    encode_test_header(raw, 0u, FRAME_YUV422_BYTES - 2u, 0u);
    CORE_CHECK(parse_frame_header(raw, &header) != 0);
    encode_test_header(raw, 0u, FRAME_YUV422_BYTES, 1u);
    CORE_CHECK(parse_frame_header(raw, &header) != 0);
    encode_test_header(raw, 0u, 64u, FRAME_MAX_RECTS + 1u);
    CORE_CHECK(parse_frame_header(raw, &header) != 0);

    struct ids_rect parsed[FRAME_MAX_RECTS];
    uint8_t rects[2u * FRAME_RECT_DESCRIPTOR_SIZE];
    encode_test_rect(rects, 0u, 0u, 16u, 8u);
    encode_test_rect(rects + FRAME_RECT_DESCRIPTOR_SIZE,
                     IDISPLAY_WIDTH - 4u, IDISPLAY_HEIGHT - 2u, 4u, 2u);
    encode_test_header(raw, 1u, 16u * 8u * 2u + 4u * 2u * 2u, 2u);
    CORE_CHECK(parse_frame_header(raw, &header) == 0);
    CORE_CHECK(parse_frame_rects(rects, &header, parsed) == 0);
    CORE_CHECK(parsed[1].x == IDISPLAY_WIDTH - 4u);

    header.size_y += 2u;
    CORE_CHECK(parse_frame_rects(rects, &header, parsed) != 0);
    header.size_y -= 2u;
    encode_test_rect(rects, 1u, 0u, 16u, 8u);
    CORE_CHECK(parse_frame_rects(rects, &header, parsed) != 0);
    encode_test_rect(rects, IDISPLAY_WIDTH - 8u, 0u, 16u, 8u);
    CORE_CHECK(parse_frame_rects(rects, &header, parsed) != 0);
    puts("self-test: end of expected rejections");

    struct damage_set from_update;
    encode_test_rect(rects, 0u, 0u, 16u, 8u);
    CORE_CHECK(parse_frame_rects(rects, &header, parsed) == 0);
    damage_set_from_update(header.rect_count, parsed, &from_update);
    CORE_CHECK(!from_update.full && from_update.rect_count == 2u);
    damage_set_from_update(0u, parsed, &from_update);
    CORE_CHECK(from_update.full);
    return 0;
}

/* 10-bit RGB: four bytes a pixel, rects need not sit on pixel pairs. */
static int test_rgb10_records(void)
{
    uint8_t raw[FRAME_HEADER_SIZE];
    struct ids_frame_header header = {
        .frame_id = 0u,
        .pts_nanos = 5u,
        .width = IDISPLAY_WIDTH,
        .height = IDISPLAY_HEIGHT,
        .fourcc = FRAME_FOURCC_L10R,
        .plane_count = 1u,
        .stride_y = FRAME_RGB10_STRIDE,
        .size_y = FRAME_RGB10_BYTES,
        .rect_count = 0u,
    };
    struct ids_frame_header parsed_header;

    CORE_CHECK(FRAME_RGB10_STRIDE == IDISPLAY_WIDTH * 4u);
    CORE_CHECK(FRAME_RGB10_BYTES == FRAME_RGB10_STRIDE * IDISPLAY_HEIGHT);
    CORE_CHECK(FRAME_MAX_BYTES >= FRAME_YUV422_BYTES);
    CORE_CHECK(frame_bytes_per_pixel(FRAME_FOURCC_YUVF) == 2u);
    CORE_CHECK(frame_bytes_per_pixel(FRAME_FOURCC_L10R) == 4u);
    CORE_CHECK(frame_bytes_per_pixel(0x34324742u) == 0u);
    /* 'l10r' is the CoreVideo code the Mac sender puts in the header. */
    CORE_CHECK(FRAME_FOURCC_L10R ==
               (((uint32_t)'l' << 24) | ((uint32_t)'1' << 16) |
                ((uint32_t)'0' << 8) | (uint32_t)'r'));

    ids_frame_header_encode(raw, &header);
    CORE_CHECK(parse_frame_header(raw, &parsed_header) == 0);
    CORE_CHECK(parsed_header.fourcc == FRAME_FOURCC_L10R);

    struct ids_rect parsed[FRAME_MAX_RECTS];
    uint8_t rects[FRAME_RECT_DESCRIPTOR_SIZE];
    encode_test_rect(rects, 1u, 3u, 3u, 2u);
    header.rect_count = 1u;
    header.size_y = 3u * 2u * 4u;
    ids_frame_header_encode(raw, &header);
    CORE_CHECK(parse_frame_header(raw, &parsed_header) == 0);
    CORE_CHECK(parse_frame_rects(rects, &parsed_header, parsed) == 0);
    CORE_CHECK(parsed[0].x == 1u && parsed[0].width == 3u);

    puts("self-test: the next rejections are expected");
    /* A 4:2:2 stride, a 4:2:2 full size, and a pair-sized payload. */
    header.rect_count = 0u;
    header.size_y = FRAME_RGB10_BYTES;
    header.stride_y = FRAME_YUV422_STRIDE;
    ids_frame_header_encode(raw, &header);
    CORE_CHECK(parse_frame_header(raw, &parsed_header) != 0);
    header.stride_y = FRAME_RGB10_STRIDE;
    header.size_y = FRAME_YUV422_BYTES;
    ids_frame_header_encode(raw, &header);
    CORE_CHECK(parse_frame_header(raw, &parsed_header) != 0);
    header.rect_count = 1u;
    header.size_y = 3u * 2u * 2u;
    ids_frame_header_encode(raw, &header);
    CORE_CHECK(parse_frame_header(raw, &parsed_header) == 0);
    CORE_CHECK(parse_frame_rects(rects, &parsed_header, parsed) != 0);
    header.fourcc = 0x34324742u;
    ids_frame_header_encode(raw, &header);
    CORE_CHECK(parse_frame_header(raw, &parsed_header) != 0);
    puts("self-test: end of expected rejections");
    return 0;
}

static int test_audio_records(void)
{
    uint8_t bytes[AUDIO_HEADER_SIZE];
    struct ids_audio_header valid = {
        .sequence = 7u,
        .pts_nanos = 123456789u,
        .frame_count = 128u,
        .sample_rate = AUDIO_SOURCE_SAMPLE_RATE,
        .channels = AUDIO_CHANNELS,
        .format = AUDIO_FORMAT_S16_LE,
    };
    struct ids_audio_header header = {0};

    ids_audio_header_encode(bytes, &valid);
    CORE_CHECK(parse_audio_header(bytes, &header) == 0);
    CORE_CHECK(header.sequence == 7u && header.pts_nanos == 123456789u &&
               header.frame_count == 128u);

    bytes[0] = 'X';
    CORE_CHECK(parse_audio_header(bytes, &header) != 0);

    struct ids_audio_header wrong = valid;
    wrong.sample_rate = 44100u;
    ids_audio_header_encode(bytes, &wrong);
    CORE_CHECK(parse_audio_header(bytes, &header) != 0);
    wrong = valid;
    wrong.frame_count = AUDIO_MAX_BLOCK_FRAMES + 1u;
    ids_audio_header_encode(bytes, &wrong);
    CORE_CHECK(parse_audio_header(bytes, &header) != 0);
    wrong = valid;
    wrong.frame_count = 0u;
    ids_audio_header_encode(bytes, &wrong);
    CORE_CHECK(parse_audio_header(bytes, &header) != 0);
    /* A refused header leaves the caller's copy alone. */
    CORE_CHECK(header.sequence == 7u && header.frame_count == 128u);

    CORE_CHECK(audio_clock_is_fresh(1000000000ULL,
                                    1000000000ULL - AUDIO_CLOCK_STALE_NS));
    CORE_CHECK(!audio_clock_is_fresh(
        1000000000ULL, 1000000000ULL - AUDIO_CLOCK_STALE_NS - 1u));
    CORE_CHECK(!audio_clock_is_fresh(999u, 1000u));
    CORE_CHECK(!audio_clock_is_fresh(1000u, 0u));
    return 0;
}

static int test_redraw_planning(void)
{
    struct damage_history history;
    memset(&history, 0, sizeof(history));
    struct ids_rect redraw[REDRAW_MAX_RECTS];
    size_t redraw_count = 0u;
    const struct damage_set a = test_damage(0u, 0u, 2u, 2u);
    const struct damage_set b = test_damage(10u, 10u, 2u, 2u);
    const struct damage_set c = test_damage(20u, 20u, 2u, 2u);
    struct damage_set full = {0};
    full.full = true;

    CORE_CHECK(!build_partial_redraw_rects(
        &history, &c, 2, redraw, REDRAW_MAX_RECTS, &redraw_count));
    damage_history_push(&history, &a);
    damage_history_push(&history, &b);
    CORE_CHECK(!build_partial_redraw_rects(
        &history, &c, 0, redraw, REDRAW_MAX_RECTS, &redraw_count));
    CORE_CHECK(build_partial_redraw_rects(
        &history, &c, 1, redraw, REDRAW_MAX_RECTS, &redraw_count));
    CORE_CHECK(redraw_count == 1u && redraw[0].x == 20u);
    CORE_CHECK(build_partial_redraw_rects(
        &history, &c, 3, redraw, REDRAW_MAX_RECTS, &redraw_count));
    CORE_CHECK(redraw_count == 3u && redraw[1].x == 10u &&
               redraw[2].x == 0u);
    CORE_CHECK(!build_partial_redraw_rects(
        &history, &c, 4, redraw, REDRAW_MAX_RECTS, &redraw_count));
    CORE_CHECK(!build_partial_redraw_rects(
        &history, &full, 1, redraw, REDRAW_MAX_RECTS, &redraw_count));
    damage_history_push(&history, &full);
    CORE_CHECK(!build_partial_redraw_rects(
        &history, &c, 2, redraw, REDRAW_MAX_RECTS, &redraw_count));
    CORE_CHECK(!build_partial_redraw_rects(
        &history, &c, 2, redraw, 1u, &redraw_count));

    for (size_t i = 0u; i < DAMAGE_HISTORY_SLOTS + 3u; ++i) {
        damage_history_push(&history, &b);
    }
    damage_history_push(&history, &a);
    CORE_CHECK(history.count == DAMAGE_HISTORY_SLOTS);
    CORE_CHECK(damage_history_get(&history, 0u)->rects[0].x == 0u);
    CORE_CHECK(damage_history_get(&history, 1u)->rects[0].x == 10u);
    CORE_CHECK(damage_history_get(&history, DAMAGE_HISTORY_SLOTS) == NULL);
    CORE_CHECK(build_partial_redraw_rects(
        &history, &c, (int)DAMAGE_HISTORY_SLOTS + 1, redraw,
        REDRAW_MAX_RECTS, &redraw_count));
    CORE_CHECK(redraw_count == DAMAGE_HISTORY_SLOTS + 1u);
    CORE_CHECK(!build_partial_redraw_rects(
        &history, &c, (int)DAMAGE_HISTORY_SLOTS + 2, redraw,
        REDRAW_MAX_RECTS, &redraw_count));

    int x = 0;
    int y = 0;
    int width = 0;
    int height = 0;
    const struct ids_rect top_left = {0u, 0u, 100u, 50u};
    frame_rect_to_gl_scissor(&top_left, &x, &y, &width, &height);
    CORE_CHECK(x == 0 && y == (int)IDISPLAY_HEIGHT - 50 &&
               width == 100 && height == 50);
    const struct ids_rect bottom = {
        IDISPLAY_WIDTH - 2u, IDISPLAY_HEIGHT - 4u, 2u, 4u};
    frame_rect_to_gl_scissor(&bottom, &x, &y, &width, &height);
    CORE_CHECK(x == (int)IDISPLAY_WIDTH - 2 && y == 0);
    return 0;
}

static int test_small_rules(void)
{
    CORE_CHECK(strcmp(stop_message(1), "Your Mac is asleep") == 0);
    CORE_CHECK(strcmp(stop_message(2), "Streaming stopped") == 0);
    CORE_CHECK(strcmp(stop_message(3), "iDisplay was quit") == 0);
    CORE_CHECK(strcmp(stop_message(5), "Reconnecting") == 0);
    CORE_CHECK(strcmp(stop_message(4), "Screen capture failed") == 0);
    CORE_CHECK(strcmp(stop_message(255), "Connection lost") == 0);

    CORE_CHECK(extension_list_contains(
        "EGL_KHR_image EGL_EXT_buffer_age EGL_MESA_x", "EGL_EXT_buffer_age"));
    CORE_CHECK(extension_list_contains("EGL_EXT_buffer_age",
                                       "EGL_EXT_buffer_age"));
    CORE_CHECK(!extension_list_contains("EGL_EXT_buffer_age_v2",
                                        "EGL_EXT_buffer_age"));
    CORE_CHECK(!extension_list_contains("XEGL_EXT_buffer_age",
                                        "EGL_EXT_buffer_age"));
    CORE_CHECK(!extension_list_contains(NULL, "EGL_EXT_buffer_age"));

    CORE_CHECK(brightness_software_scale(0u) == 0.0);
    CORE_CHECK(brightness_software_scale(
                   BRIGHTNESS_SOFTWARE_FLOOR_UNIT) == 1.0);
    CORE_CHECK(brightness_software_scale(BRIGHTNESS_FINE_STEPS) == 1.0);

    char host[64];
    char service[16];
    CORE_CHECK(split_bind_target("[fe80::1%thunderbolt0]:59202",
                                 host, sizeof(host),
                                 service, sizeof(service)) == 0);
    CORE_CHECK(strcmp(host, "fe80::1%thunderbolt0") == 0 &&
               strcmp(service, "59202") == 0);
    CORE_CHECK(split_bind_target("127.0.0.1:59202", host, sizeof(host),
                                 service, sizeof(service)) != 0);
    return 0;
}

static bool near(double a, double b)
{
    const double d = a - b;
    return d < 1e-9 && d > -1e-9;
}

static int test_frame_ack(void)
{
    const struct ids_frame_ack ack = {
        .frame_id = 0x0102030405060708ull,
        .present_us = 20000u,
        .ack_delay_us = 500u,
    };
    uint8_t bytes[IDS_ACK_SIZE];
    ids_frame_ack_encode(bytes, &ack);
    CORE_CHECK(memcmp(bytes, GOLDEN_ACK, sizeof(bytes)) == 0);

    struct ids_frame_ack parsed = {0};
    CORE_CHECK(ids_frame_ack_decode(GOLDEN_ACK, &parsed) == IDS_RECORD_OK);
    CORE_CHECK(parsed.frame_id == ack.frame_id &&
               parsed.present_us == 20000u && parsed.ack_delay_us == 500u);

    bytes[7] ^= 1u;
    CORE_CHECK(ids_frame_ack_decode(bytes, &parsed) == IDS_RECORD_MAGIC);
    bytes[7] ^= 1u;
    bytes[11] = 0x40;
    CORE_CHECK(ids_frame_ack_decode(bytes, &parsed) == IDS_RECORD_SIZE);

    CORE_CHECK(span_microseconds(1.0, 1.020) == 20000u ||
               span_microseconds(1.0, 1.020) == 19999u);
    CORE_CHECK(span_microseconds(2.0, 1.0) == 0u);
    CORE_CHECK(span_microseconds(0.0, 5000.0) == UINT32_MAX);
    return 0;
}

static int test_present_timing(void)
{
    /* 5120x2880 at 60 Hz: 5280 x 2962 totals on a 938.36 MHz clock. */
    const double period = refresh_period_seconds(938360u, 5280u, 2962u, 60u);
    CORE_CHECK(period > 0.01666 && period < 0.01667);
    CORE_CHECK(near(refresh_period_seconds(0u, 0u, 0u, 60u), 1.0 / 60.0));
    CORE_CHECK(refresh_period_seconds(0u, 0u, 0u, 0u) == 0.0);
    CORE_CHECK(refresh_period_seconds(1u, 5280u, 2962u, 60u) == 0.0);

    /* The next vblank is counted on from the last stamped one. */
    CORE_CHECK(near(next_vblank_after(10.001, 10.0, 0.016), 10.016));
    CORE_CHECK(near(next_vblank_after(10.033, 10.0, 0.016), 10.048));
    CORE_CHECK(next_vblank_after(10.0, 0.0, 0.016) == 0.0);
    CORE_CHECK(next_vblank_after(10.0, 10.5, 0.016) == 0.0);
    CORE_CHECK(next_vblank_after(12.0, 10.0, 0.016) == 0.0);
    CORE_CHECK(next_vblank_after(10.001, 10.0, 0.0) == 0.0);

    /* The cost estimate follows the slowest frame seen lately, then decays. */
    struct present_cost cost = PRESENT_COST_INITIAL;
    const uint32_t full = FRAME_YUV422_BYTES;
    CORE_CHECK(present_cost_estimate_ms(&cost, 0u) > 2.0);
    present_cost_observe(&cost, 4096u, 5.0);
    CORE_CHECK(near(cost.base_ms, 5.0));
    present_cost_observe(&cost, 4096u, 1.0);
    CORE_CHECK(near(cost.base_ms, 4.8));
    const double before = cost.ms_per_mib;
    present_cost_observe(&cost, full, 4.8 + 28.125 * 1.0);
    CORE_CHECK(cost.ms_per_mib > before && near(cost.ms_per_mib, 1.0));
    present_cost_observe(&cost, full, 1.0);
    CORE_CHECK(near(cost.ms_per_mib, 0.95));
    present_cost_observe(&cost, full, -1.0);
    CORE_CHECK(near(cost.ms_per_mib, 0.95));
    CORE_CHECK(present_cost_estimate_ms(&cost, full) >
               present_cost_estimate_ms(&cost, full / 2u));

    /* A vblank at 1.0166. Costs of 2 ms each, 2 ms of margin. */
    struct latch_input in = {
        .now = 1.0005,
        .next_vblank = 1.0166,
        .received_at = 0.9900,
        .source_interval = 0.0166,
        .newer_ready = true,
        .cost_in_hand_ms = 2.0,
        .cost_newer_ms = 2.0,
    };
    /* A newer frame is there and both fit: the one in hand is not flipped. */
    CORE_CHECK(latch_decide(&in).action == LATCH_SKIP);
    /* Too close to the vblank for both: show what is in hand. */
    in.now = 1.0120;
    CORE_CHECK(latch_decide(&in).action == LATCH_PRESENT);
    /* Two full frames never fit in one refresh. */
    in.now = 1.0005;
    in.cost_in_hand_ms = 9.0;
    in.cost_newer_ms = 9.0;
    CORE_CHECK(latch_decide(&in).action == LATCH_PRESENT);

    /* One refresh behind: the frame in hand arrived 10.5 ms ago, so its
     * successor is due 6.1 ms from now plus the grace, well before the
     * vblank. Wait for it. */
    in.newer_ready = false;
    in.cost_in_hand_ms = 2.0;
    in.cost_newer_ms = 2.0;
    struct latch_decision decision = latch_decide(&in);
    CORE_CHECK(decision.action == LATCH_WAIT);
    CORE_CHECK(near(decision.wait_until, 0.9900 + 0.0166 + 0.0015));
    /* It did not come: once the wait is over the frame in hand is shown,
     * and still makes the vblank. */
    in.now = decision.wait_until;
    CORE_CHECK(latch_decide(&in).action == LATCH_PRESENT);
    CORE_CHECK(in.now + in.cost_in_hand_ms / 1000.0 + LATCH_MARGIN_SECONDS <
               in.next_vblank);

    /* A frame picked up as it arrives has no successor due before the
     * vblank: nothing to wait for, as before these rules. */
    in.now = 1.0005;
    in.received_at = 1.0004;
    CORE_CHECK(latch_decide(&in).action == LATCH_PRESENT);
    /* The source is not sending a frame per refresh. */
    in.received_at = 0.9900;
    in.source_interval = 0.0;
    CORE_CHECK(latch_decide(&in).action == LATCH_PRESENT);
    /* The vblank is unknown. */
    in.source_interval = 0.0166;
    in.next_vblank = 0.0;
    CORE_CHECK(latch_decide(&in).action == LATCH_PRESENT);
    in.newer_ready = true;
    CORE_CHECK(latch_decide(&in).action == LATCH_PRESENT);
    return 0;
}

int idisplay_core_self_test(void)
{
    return test_golden_records() || test_frame_records() ||
           test_rgb10_records() || test_audio_records() || test_redraw_planning() ||
           test_small_rules() || test_frame_ack() || test_present_timing();
}

#ifdef IDISPLAY_CORE_TEST_MAIN
int main(void)
{
    if (idisplay_core_self_test() != 0) {
        return 1;
    }
    puts("imac5k core tests passed");
    return 0;
}
#endif
