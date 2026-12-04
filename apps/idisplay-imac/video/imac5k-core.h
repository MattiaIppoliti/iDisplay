/* imac5k-core.h: the video worker's rules that need no GPU, no DRM device and
 * no socket.
 *
 *   - which transport records the worker accepts, and why it refuses the rest
 *   - which panel rectangles a back buffer of a given age has to redraw
 *   - how a brightness unit below the backlight's floor dims the picture
 *
 * Nothing here includes a Linux header, so `make host-test` compiles and runs
 * these rules on the development Mac. The worker's --self-test runs the same
 * checks (imac5k-core-test.c). */

#ifndef IDISPLAY_IMAC5K_CORE_H
#define IDISPLAY_IMAC5K_CORE_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>

#include "../../helper-macos/Sources/IDisplayWire/include/IDisplayWire.h"

#define IDISPLAY_WIDTH 5120u
#define IDISPLAY_HEIGHT 2880u

#define FRAME_HEADER_SIZE IDS_FRAME_HEADER_SIZE
#define FRAME_FOURCC_YUVF IDS_FOURCC_YUVF
#define FRAME_FOURCC_L10R IDS_FOURCC_L10R
#define FRAME_YUV422_STRIDE 10240u
#define FRAME_YUV422_BYTES 29491200u
#define FRAME_RGB10_STRIDE 20480u
#define FRAME_RGB10_BYTES 58982400u
/* The largest payload one update can carry: a full L10R frame. */
#define FRAME_MAX_BYTES FRAME_RGB10_BYTES
#define FRAME_RECT_DESCRIPTOR_SIZE IDS_RECT_SIZE
#define FRAME_MAX_RECTS 64u
#define DAMAGE_HISTORY_SLOTS 8u
#define REDRAW_MAX_RECTS (FRAME_MAX_RECTS * DAMAGE_HISTORY_SLOTS)
#define BRIGHTNESS_FINE_STEPS 64u
#define BRIGHTNESS_SOFTWARE_FLOOR_UNIT 13u

#define AUDIO_HEADER_SIZE IDS_AUDIO_HEADER_SIZE
#define AUDIO_SOURCE_SAMPLE_RATE 48000u
#define AUDIO_CHANNELS 2u
#define AUDIO_FORMAT_S16_LE 1u
#define AUDIO_MAX_BLOCK_FRAMES 1024u
#define AUDIO_CLOCK_STALE_NS 100000000ULL

/* ---- Transport records -------------------------------------------------- */

/* Two bytes a pixel for 4:2:2, four for 10-bit RGB. 0 for any other fourcc. */
static inline uint32_t frame_bytes_per_pixel(uint32_t fourcc)
{
    switch (fourcc) {
    case FRAME_FOURCC_YUVF: return 2u;
    case FRAME_FOURCC_L10R: return 4u;
    default: return 0u;
    }
}

static inline const char *frame_format_name(uint32_t fourcc)
{
    return fourcc == FRAME_FOURCC_L10R ? "l10r" : "yuvf";
}

/* The video the worker shows: one plane at the panel's native 5120x2880,
 * either full-range 4:2:2 (yuvf, the default) or 10-bit RGB (l10r). A full
 * frame carries every byte; a delta carries fewer. */
static inline int parse_frame_header(const uint8_t bytes[FRAME_HEADER_SIZE],
                                     struct ids_frame_header *header)
{
    switch (ids_frame_header_decode(bytes, header)) {
    case IDS_RECORD_OK:
        break;
    case IDS_RECORD_SIZE:
        fprintf(stderr, "unsupported transport header size %u\n",
                ids_record_declared_size(bytes));
        return -1;
    default:
        fprintf(stderr, "invalid transport magic\n");
        return -1;
    }

    if (header->width != IDISPLAY_WIDTH ||
        header->height != IDISPLAY_HEIGHT) {
        fprintf(stderr, "unexpected frame geometry %ux%u\n",
                header->width, header->height);
        return -1;
    }

    const uint32_t bytes_per_pixel = frame_bytes_per_pixel(header->fourcc);
    if (bytes_per_pixel == 0u) {
        fprintf(stderr,
                "unsupported frame format fourcc=0x%08x planes=%u\n",
                header->fourcc, header->plane_count);
        return -1;
    }

    const char *name = frame_format_name(header->fourcc);
    const uint32_t stride = IDISPLAY_WIDTH * bytes_per_pixel;
    const uint32_t full_bytes = stride * IDISPLAY_HEIGHT;

    if (header->plane_count != 1u ||
        header->stride_y != stride ||
        header->stride_uv != 0u ||
        header->size_uv != 0u ||
        header->rect_count > FRAME_MAX_RECTS) {
        fprintf(stderr,
                "unexpected %s layout planes=%u strides=%u/%u "
                "sizes=%u/%u rects=%u\n",
                name, header->plane_count, header->stride_y,
                header->stride_uv, header->size_y, header->size_uv,
                header->rect_count);
        return -1;
    }

    if (header->rect_count == 0u) {
        if (header->size_y != full_bytes) {
            fprintf(stderr,
                    "unexpected full %s payload size=%u\n",
                    name, header->size_y);
            return -1;
        }
    } else if (header->size_y == 0u ||
               header->size_y >= full_bytes) {
        fprintf(stderr,
                "unexpected delta %s payload size=%u rects=%u\n",
                name, header->size_y, header->rect_count);
        return -1;
    }

    return 0;
}

/* The header->rect_count descriptors that follow a delta header. Each rect
 * lies inside the panel, 4:2:2 rects on even x and width (whole pairs), and
 * together they account for exactly the payload the header announced. */
static inline int parse_frame_rects(const uint8_t *bytes,
                                    const struct ids_frame_header *header,
                                    struct ids_rect *rects)
{
    const uint32_t bytes_per_pixel = frame_bytes_per_pixel(header->fourcc);
    const bool pairs = header->fourcc == FRAME_FOURCC_YUVF;
    uint64_t expected_payload = 0u;

    for (uint32_t i = 0; i < header->rect_count; ++i) {
        struct ids_rect *rect = &rects[i];
        ids_rect_decode(bytes + (size_t)i * FRAME_RECT_DESCRIPTOR_SIZE, rect);

        if (rect->width == 0u || rect->height == 0u ||
            (pairs && ((rect->x & 1u) != 0u || (rect->width & 1u) != 0u)) ||
            rect->x >= IDISPLAY_WIDTH ||
            rect->y >= IDISPLAY_HEIGHT ||
            rect->width > IDISPLAY_WIDTH - rect->x ||
            rect->height > IDISPLAY_HEIGHT - rect->y) {
            fprintf(stderr,
                    "invalid %s delta rect %u: x=%u y=%u w=%u h=%u\n",
                    frame_format_name(header->fourcc),
                    i, rect->x, rect->y, rect->width, rect->height);
            return -1;
        }

        expected_payload +=
            (uint64_t)rect->width * (uint64_t)rect->height * bytes_per_pixel;
    }

    if (expected_payload != header->size_y) {
        fprintf(stderr,
                "delta payload mismatch expected=%llu header=%u rects=%u\n",
                (unsigned long long)expected_payload,
                header->size_y, header->rect_count);
        return -1;
    }

    return 0;
}

/* 48 kHz stereo signed 16-bit blocks of at most AUDIO_MAX_BLOCK_FRAMES. */
static inline int parse_audio_header(const uint8_t bytes[AUDIO_HEADER_SIZE],
                                     struct ids_audio_header *header)
{
    struct ids_audio_header decoded;
    if (ids_audio_header_decode(bytes, &decoded) != IDS_RECORD_OK) {
        return -1;
    }

    if (decoded.frame_count == 0u ||
        decoded.frame_count > AUDIO_MAX_BLOCK_FRAMES ||
        decoded.sample_rate != AUDIO_SOURCE_SAMPLE_RATE ||
        decoded.channels != AUDIO_CHANNELS ||
        decoded.format != AUDIO_FORMAT_S16_LE) {
        return -1;
    }

    *header = decoded;
    return 0;
}

/* The audio clock steers video only while audio keeps arriving. */
static inline bool audio_clock_is_fresh(uint64_t now_nanos,
                                        uint64_t update_nanos)
{
    return update_nanos != 0u &&
           now_nanos >= update_nanos &&
           now_nanos - update_nanos <= AUDIO_CLOCK_STALE_NS;
}

static inline const char *stop_message(uint8_t reason)
{
    switch (reason) {
    case IDS_STOP_ASLEEP: return "Your Mac is asleep";
    case IDS_STOP_STOPPED: return "Streaming stopped";
    case IDS_STOP_QUIT: return "iDisplay was quit";
    case IDS_STOP_CAPTURE_FAILED: return "Screen capture failed";
    case IDS_STOP_RESTARTING: return "Reconnecting";
    default: return "Connection lost";
    }
}

/* "[IPv6%scope]:port" into its two parts. */
static inline int split_bind_target(const char *text,
                                    char *host, size_t host_size,
                                    char *service, size_t service_size)
{
    if (text[0] != '[') {
        return -1;
    }

    const char *closing = strchr(text + 1, ']');
    if (closing == NULL || closing == text + 1 ||
        closing[1] != ':' || closing[2] == '\0') {
        return -1;
    }

    const char *host_start = text + 1;
    const char *service_start = closing + 2;
    const size_t host_length = (size_t)(closing - host_start);
    const size_t service_length = strlen(service_start);
    if (host_length >= host_size || service_length >= service_size) {
        return -1;
    }

    memcpy(host, host_start, host_length);
    host[host_length] = '\0';
    memcpy(service, service_start, service_length + 1u);
    return 0;
}

/* ---- Damage and redraw planning ----------------------------------------- */

/*
 * Damage of one presented update, in panel pixels with a top-left origin. A
 * full update (rect_count == 0 on the wire) invalidates the whole panel.
 */
struct damage_set {
    bool full;
    uint32_t rect_count;
    struct ids_rect rects[FRAME_MAX_RECTS];
};

static inline void damage_set_from_update(uint32_t rect_count,
                                          const struct ids_rect *rects,
                                          struct damage_set *damage)
{
    memset(damage, 0, sizeof(*damage));
    if (rect_count == 0u || rect_count > FRAME_MAX_RECTS) {
        damage->full = true;
        return;
    }

    damage->rect_count = rect_count;
    memcpy(damage->rects, rects, (size_t)rect_count * sizeof(rects[0]));
}

/* What each of the last swaps changed, for EGL buffer-age repair.
 * Zero-initialised is empty. */
struct damage_history {
    struct damage_set sets[DAMAGE_HISTORY_SLOTS];
    size_t next;
    size_t count;
};

static inline void damage_history_push(struct damage_history *history,
                                       const struct damage_set *damage)
{
    history->sets[history->next] = *damage;
    history->next = (history->next + 1u) % DAMAGE_HISTORY_SLOTS;
    if (history->count < DAMAGE_HISTORY_SLOTS) {
        history->count += 1u;
    }
}

/* back == 0 is the most recently pushed update. */
static inline const struct damage_set *damage_history_get(
    const struct damage_history *history,
    size_t back)
{
    if (back >= history->count) {
        return NULL;
    }
    const size_t index =
        (history->next + DAMAGE_HISTORY_SLOTS - 1u - back) %
        DAMAGE_HISTORY_SLOTS;
    return &history->sets[index];
}

static inline bool append_redraw_rects(const struct damage_set *damage,
                                       struct ids_rect *rects,
                                       size_t capacity,
                                       size_t *count)
{
    if (damage->full || damage->rect_count > capacity - *count) {
        return false;
    }
    memcpy(rects + *count, damage->rects,
           (size_t)damage->rect_count * sizeof(damage->rects[0]));
    *count += damage->rect_count;
    return true;
}

/*
 * EGL_EXT_buffer_age: a back buffer of age N still holds the image presented
 * N swaps ago, so it needs this update's damage plus the damage of the N - 1
 * updates presented since. Age 0 (undefined contents), any full update in that
 * window, missing history, or more rects than the scissor budget all fall
 * back to a full redraw, which the caller reports by a false return.
 */
static inline bool build_partial_redraw_rects(
    const struct damage_history *history,
    const struct damage_set *current,
    int buffer_age,
    struct ids_rect *rects,
    size_t capacity,
    size_t *count)
{
    *count = 0u;
    if (current->full || current->rect_count == 0u || buffer_age <= 0) {
        return false;
    }

    const size_t history_needed = (size_t)buffer_age - 1u;
    if (history_needed > history->count) {
        return false;
    }

    if (!append_redraw_rects(current, rects, capacity, count)) {
        *count = 0u;
        return false;
    }
    for (size_t back = 0u; back < history_needed; ++back) {
        const struct damage_set *previous = damage_history_get(history, back);
        if (previous == NULL ||
            !append_redraw_rects(previous, rects, capacity, count)) {
            *count = 0u;
            return false;
        }
    }
    return *count > 0u;
}

/* Panel rects use a top-left origin; glScissor uses bottom-left. */
static inline void frame_rect_to_gl_scissor(const struct ids_rect *rect,
                                            int *x, int *y,
                                            int *width, int *height)
{
    *x = (int)rect->x;
    *y = (int)(IDISPLAY_HEIGHT - rect->y - rect->height);
    *width = (int)rect->width;
    *height = (int)rect->height;
}

/* Whole-token match in a space-separated EGL/GL extension string. */
static inline bool extension_list_contains(const char *list, const char *name)
{
    if (list == NULL || name == NULL || name[0] == '\0') {
        return false;
    }

    const size_t name_length = strlen(name);
    const char *cursor = list;
    while ((cursor = strstr(cursor, name)) != NULL) {
        const bool starts = cursor == list || cursor[-1] == ' ';
        const char end = cursor[name_length];
        if (starts && (end == '\0' || end == ' ')) {
            return true;
        }
        cursor += name_length;
    }
    return false;
}

/* ---- Brightness below the backlight's floor ------------------------------ */

/* From the floor unit up the backlight does the work and the picture is shown
 * as sent. Below it the backlight is at its minimum and the shader scales. */
static inline uint8_t brightness_software_unit(uint8_t fine_unit)
{
    return (uint32_t)fine_unit < BRIGHTNESS_SOFTWARE_FLOOR_UNIT
        ? fine_unit
        : (uint8_t)BRIGHTNESS_SOFTWARE_FLOOR_UNIT;
}

static inline double brightness_software_scale(uint8_t fine_unit)
{
    return (double)brightness_software_unit(fine_unit) /
           (double)BRIGHTNESS_SOFTWARE_FLOOR_UNIT;
}

/* ---- Which frame the next vblank shows ------------------------------------
 *
 * A page flip takes effect at the next vblank and a second one cannot be
 * queued behind it, so the panel takes one frame per refresh. Every update
 * still has to be applied, in order, because deltas build on each other. What
 * can be chosen is which of them is flipped.
 *
 * Flipping every update as it is picked up has a stable bad state. After one
 * late frame the worker flips frame N right after a vblank, and frame N+1,
 * which arrives a few milliseconds later, waits a whole refresh for that flip
 * to complete. Nothing drains it: source and panel both run at 60 Hz, so the
 * worker stays one refresh behind for as long as the picture keeps moving.
 *
 * latch_decide ends that. With the frame in hand and the next vblank known:
 *
 *   SKIP    a newer frame has arrived and both can be applied before the
 *           vblank: apply the one in hand without flipping it.
 *   WAIT    the source is sending a frame per refresh, the next one is due,
 *           and it would still make the vblank: give it until wait_until.
 *   PRESENT otherwise. This is also the answer whenever a number is unknown,
 *           and it is what the worker did before these rules existed.
 *
 * Neither SKIP nor WAIT moves a frame to a later vblank than PRESENT would
 * have: both are taken only when the work still fits before the same one. */

#define LATCH_MARGIN_SECONDS 0.002
#define LATCH_ARRIVAL_GRACE_SECONDS 0.0015
#define LATCH_VBLANK_STALE_SECONDS 1.0

/* What applying an update costs, learned from the frames already shown: a
 * fixed part and a part per mebibyte uploaded. Each is the largest value
 * seen lately and decays slowly, so one slow frame keeps the estimate high
 * for about a second. */
struct present_cost {
    double base_ms;
    double ms_per_mib;
};

#define PRESENT_COST_INITIAL {2.0, 0.35}
#define PRESENT_COST_SMALL_BYTES 1048576u
#define PRESENT_COST_DECAY 0.05
#define PRESENT_COST_SAFETY 1.15

static inline double present_cost_mib(uint32_t bytes)
{
    return (double)bytes / 1048576.0;
}

static inline double present_cost_estimate_ms(const struct present_cost *cost,
                                              uint32_t bytes)
{
    return (cost->base_ms + cost->ms_per_mib * present_cost_mib(bytes)) *
           PRESENT_COST_SAFETY;
}

static inline double present_cost_envelope(double current, double seen)
{
    return seen >= current
        ? seen
        : current - (current - seen) * PRESENT_COST_DECAY;
}

static inline void present_cost_observe(struct present_cost *cost,
                                        uint32_t bytes, double ms)
{
    if (!(ms >= 0.0)) {
        return;
    }
    if (bytes < PRESENT_COST_SMALL_BYTES) {
        cost->base_ms = present_cost_envelope(cost->base_ms, ms);
        return;
    }
    const double over_base = ms > cost->base_ms ? ms - cost->base_ms : 0.0;
    cost->ms_per_mib = present_cost_envelope(
        cost->ms_per_mib, over_base / present_cost_mib(bytes));
}

/* Seconds per refresh from a mode's pixel clock (kHz) and totals, or from its
 * nominal rate when the clock is missing. 0 when neither gives a rate between
 * 20 and 250 Hz. */
static inline double refresh_period_seconds(uint32_t clock_khz,
                                            uint32_t htotal, uint32_t vtotal,
                                            uint32_t nominal_hz)
{
    double period = 0.0;
    if (clock_khz != 0u && htotal != 0u && vtotal != 0u) {
        period = (double)htotal * (double)vtotal /
                 ((double)clock_khz * 1000.0);
    } else if (nominal_hz != 0u) {
        period = 1.0 / (double)nominal_hz;
    }
    return period >= 1.0 / 250.0 && period <= 1.0 / 20.0 ? period : 0.0;
}

/* The first vblank after `now`, counted on from the last one the kernel
 * stamped. 0 when there is no stamp, it is not in the past, or it is too old
 * to count from. */
static inline double next_vblank_after(double now, double last_vblank,
                                       double period)
{
    if (period <= 0.0 || last_vblank <= 0.0 || last_vblank > now ||
        now - last_vblank > LATCH_VBLANK_STALE_SECONDS) {
        return 0.0;
    }
    const double elapsed = now - last_vblank;
    const double whole = (double)(uint64_t)(elapsed / period);
    return last_vblank + (whole + 1.0) * period;
}

enum latch_action {
    LATCH_PRESENT = 0,
    LATCH_SKIP,
    LATCH_WAIT,
};

/* Times are seconds on the worker's monotonic clock. */
struct latch_input {
    double now;
    /* 0 when unknown. */
    double next_vblank;
    /* When the frame in hand finished arriving. */
    double received_at;
    /* One refresh period while the source sends a frame per refresh, else 0. */
    double source_interval;
    bool newer_ready;
    /* To apply the frame in hand, and to apply the one that would replace
     * it: the newer frame when it is there, a guess when it is awaited. */
    double cost_in_hand_ms;
    double cost_newer_ms;
};

struct latch_decision {
    enum latch_action action;
    double wait_until;
};

static inline struct latch_decision latch_decide(const struct latch_input *in)
{
    struct latch_decision decision = {LATCH_PRESENT, 0.0};
    if (in->next_vblank <= in->now) {
        return decision;
    }

    /* The last moment both updates can start and still make the vblank. */
    const double both_start =
        in->next_vblank - LATCH_MARGIN_SECONDS -
        (in->cost_in_hand_ms + in->cost_newer_ms) / 1000.0;

    if (in->newer_ready) {
        if (in->now <= both_start) {
            decision.action = LATCH_SKIP;
        }
        return decision;
    }

    if (in->source_interval > 0.0 && in->received_at > 0.0) {
        const double due =
            in->received_at + in->source_interval + LATCH_ARRIVAL_GRACE_SECONDS;
        if (in->now < due && due <= both_start) {
            decision.action = LATCH_WAIT;
            decision.wait_until = due;
        }
    }
    return decision;
}

/* A frame ack's two durations in microseconds, from times on one clock.
 * A negative span is 0 and a long one stops at the field's limit. */
static inline uint32_t span_microseconds(double from, double to)
{
    const double micros = (to - from) * 1000000.0;
    if (!(micros > 0.0)) {
        return 0u;
    }
    return micros >= 4294967295.0 ? UINT32_MAX : (uint32_t)micros;
}

int idisplay_core_self_test(void);

#endif
