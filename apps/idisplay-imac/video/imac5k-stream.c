#define _GNU_SOURCE

#include <arpa/inet.h>
#include <errno.h>
#include <fcntl.h>
#include <netdb.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <poll.h>
#include <pthread.h>
#include <signal.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <time.h>
#include <unistd.h>

#include <EGL/egl.h>
#include <EGL/eglext.h>
#include <GLES2/gl2.h>
#include <drm_fourcc.h>
#include <gbm.h>
#include <xf86drm.h>
#include <xf86drmMode.h>

#include "imac5k-audio.h"
#include "imac5k-core.h"
#include "imac5k-kms.h"
#include "imac5k-overlay.h"

#ifndef EGL_PLATFORM_GBM_KHR
#define EGL_PLATFORM_GBM_KHR 0x31D7
#endif

#ifndef EGL_BUFFER_AGE_EXT
#define EGL_BUFFER_AGE_EXT 0x313D
#endif

#define IDS_STRINGIFY_(v) #v
#define IDS_STRINGIFY(v) IDS_STRINGIFY_(v)
#define DEFAULT_BIND "[::]:" IDS_STRINGIFY(IDS_VIDEO_PORT)
#define FRAME_MAILBOX_SLOTS 3u
#define VIDEO_AUDIO_PRESENT_LEAD_NS 8000000ULL
#define VIDEO_AUDIO_MAX_WAIT_NS 8000000ULL
#define VIDEO_AUDIO_DROP_LATE_MS 25.0
/* Night Shift multiplies the picture by this warm white, about 3400 K. */
#define NIGHT_TINT_R 1.0f
#define NIGHT_TINT_G 0.80f
#define NIGHT_TINT_B 0.60f

static volatile sig_atomic_t stop_requested = 0;

struct drm_fb {
    uint32_t fb_id;
};

struct timing_stat {
    uint64_t count;
    double sum_ms;
    double max_ms;
};

struct stream_metrics {
    uint64_t frames;
    uint64_t sync_drops;
    /* Frames applied but not flipped because a newer one made the same
     * vblank, and frames held back to see whether one would. */
    uint64_t latch_skips;
    uint64_t latch_waits;
    /* From a frame's last byte to the vblank that shows it. */
    struct timing_stat present;
    uint64_t presentation_skips;
    uint64_t presentation_order_errors;
    uint64_t previous_frame_id;
    bool have_previous_frame_id;
    double first_wall_seconds;
    double last_wall_seconds;
    struct timing_stat audio_sync_wait;
    uint64_t audio_sync_wait_caps;
    struct timing_stat render;
    struct timing_stat flip;
    struct timing_stat total;
};

enum frame_slot_state {
    FRAME_SLOT_FREE = 0,
    FRAME_SLOT_RECEIVING,
    FRAME_SLOT_READY,
    FRAME_SLOT_DISPLAY,
};

struct frame_slot {
    struct ids_frame_header header;
    struct ids_rect rects[FRAME_MAX_RECTS];
    uint8_t *plane_y;
    double receive_ms;
    /* When the last payload byte was read, and how long after the frame
     * before it; 0 for the first frame. Monotonic seconds. */
    double received_at;
    double arrival_gap;
    enum frame_slot_state state;
};

struct frame_mailbox {
    pthread_mutex_t mutex;
    pthread_cond_t ready;
    pthread_cond_t free_slot;
    struct frame_slot slots[FRAME_MAILBOX_SLOTS];
    int ready_queue[FRAME_MAILBOX_SLOTS];
    size_t ready_head;
    size_t ready_tail;
    size_t ready_count;
    size_t max_ready_count;
    uint64_t received_frames;
    uint64_t received_full_frames;
    uint64_t received_delta_frames;
    uint64_t received_delta_rects;
    uint64_t transport_sequence_errors;
    uint64_t previous_received_id;
    bool have_previous_received_id;
    uint64_t first_pts_nanos;
    uint64_t last_pts_nanos;
    struct timing_stat receive;
    struct timing_stat free_slot_wait;
    double last_received_at;
    bool closed;
    bool failed;
    int client_fd;
    /* The first frame's fourcc; every later frame must match it. */
    uint32_t session_fourcc;
    struct idisplay_overlay *cursor;
    uint32_t crtc_id;
    const char *stop_message;
    bool cursor_ready;
    bool cursor_visible;
    uint32_t cursor_x;
    uint32_t cursor_y;
};

struct renderer {
    int drm_fd;
    const struct idisplay_scanout_target *target;
    struct gbm_device *gbm_device;
    struct gbm_surface *gbm_surface;
    EGLDisplay egl_display;
    EGLConfig egl_config;
    EGLContext egl_context;
    EGLSurface egl_surface;
    GLuint program_yuv422;
    GLuint vertex_buffer;
    GLuint texture_yuv422;
    GLint uniform_yuv422;
    GLint uniform_brightness_yuv422;
    GLint uniform_tint_yuv422;
    GLint uniform_tint_rgb10;
    /* The layout of the frames in the textures, for a redraw without one. */
    uint32_t last_fourcc;
    bool night;
    /* Built only for a session whose frames are 10-bit RGB (l10r). */
    bool rgb10_frames;
    GLuint program_rgb10;
    GLuint texture_rgb10;
    GLint uniform_rgb10;
    GLint uniform_brightness_rgb10;
    /* GBM_FORMAT_XRGB8888, or XRGB2101010 when a 10-bit session got a
     * 10-bit scanout buffer. */
    uint32_t scanout_format;
    /* The connector's "max bpc" before this renderer raised it. */
    bool max_bpc_raised;
    uint64_t previous_max_bpc;
    bool has_buffer_age;
    struct damage_history damage_history;
    uint64_t full_redraw_frames;
    uint64_t partial_redraw_frames;
    uint64_t partial_redraw_rects;
    uint64_t buffer_age_zero_frames;
    uint64_t buffer_age_history_fallbacks;
    uint64_t buffer_age_query_failures;
    EGLint max_buffer_age;
    struct gbm_bo *current_bo;
    struct gbm_bo *pending_bo;
    bool modeset_active;
    bool flip_pending;
    int brightness_fd;
    uint8_t brightness_unit;
    bool brightness_redraw_pending;
};

static int renderer_drain_brightness(struct renderer *renderer)
{
    if (renderer->brightness_fd < 0) {
        return 0;
    }

    const uint8_t previous_software_unit =
        brightness_software_unit(renderer->brightness_unit);
    uint8_t buffer[64];
    bool changed = false;

    for (;;) {
        const ssize_t count =
            read(renderer->brightness_fd, buffer, sizeof(buffer));
        if (count > 0) {
            for (ssize_t i = 0; i < count; ++i) {
                if ((uint32_t)buffer[i] <= BRIGHTNESS_FINE_STEPS) {
                    renderer->brightness_unit = buffer[i];
                    changed = true;
                } else if (buffer[i] == IDS_WORKER_NIGHT_ON ||
                           buffer[i] == IDS_WORKER_NIGHT_OFF) {
                    const bool night = buffer[i] == IDS_WORKER_NIGHT_ON;
                    if (night != renderer->night) {
                        renderer->night = night;
                        renderer->brightness_redraw_pending = true;
                        printf("night shift: %s\n", night ? "on" : "off");
                    }
                } else {
                    fprintf(stderr,
                            "ignoring invalid logical brightness unit %u\n",
                            (unsigned)buffer[i]);
                }
            }
            continue;
        }
        if (count == 0) {
            close(renderer->brightness_fd);
            renderer->brightness_fd = -1;
            break;
        }
        if (errno == EINTR) {
            continue;
        }
        if (errno == EAGAIN || errno == EWOULDBLOCK) {
            break;
        }
        fprintf(stderr, "brightness pipe read failed: %s\n", strerror(errno));
        return -1;
    }

    if (changed) {
        const uint8_t software_unit =
            brightness_software_unit(renderer->brightness_unit);
        if (software_unit != previous_software_unit) {
            renderer->brightness_redraw_pending = true;
        }
    }
    return 0;
}

static int renderer_configure_brightness(
    struct renderer *renderer,
    int brightness_fd)
{
    renderer->brightness_fd = brightness_fd;
    renderer->brightness_unit = BRIGHTNESS_FINE_STEPS;
    renderer->brightness_redraw_pending = false;

    if (brightness_fd >= 0) {
        const int flags = fcntl(brightness_fd, F_GETFL);
        if (flags < 0 ||
            fcntl(brightness_fd, F_SETFL, flags | O_NONBLOCK) != 0) {
            fprintf(stderr,
                    "failed to configure brightness pipe: %s\n",
                    strerror(errno));
            return -1;
        }
    }

    printf(
        "brightness output: fd=%d floor=%u/%u software_dim=shader\n",
        brightness_fd,
        BRIGHTNESS_SOFTWARE_FLOOR_UNIT,
        BRIGHTNESS_FINE_STEPS);

    return renderer_drain_brightness(renderer);
}

static void handle_signal(int signal_number)
{
    (void)signal_number;
    stop_requested = 1;
}

static int disable_target_crtc(
    int fd,
    const struct idisplay_scanout_target *target)
{
    return drmModeSetCrtc(fd, target->crtc_id, 0, 0, 0, NULL, 0, NULL);
}

static double monotonic_seconds(void)
{
    struct timespec now;
    if (clock_gettime(CLOCK_MONOTONIC, &now) != 0) {
        return 0.0;
    }

    return (double)now.tv_sec + (double)now.tv_nsec / 1000000000.0;
}

static double wait_for_audio_timeline(
    const struct idisplay_audio_sink *audio_sink,
    uint64_t frame_pts_nanos,
    double *waited_ms,
    bool *wait_cap_reached)
{
    uint64_t audio_pts_nanos = 0u;
    const double wait_start = monotonic_seconds();
    const double wait_deadline =
        wait_start + (double)VIDEO_AUDIO_MAX_WAIT_NS / 1000000000.0;

    *wait_cap_reached = false;

    while (!stop_requested &&
           idisplay_audio_sink_master_pts(
               audio_sink, &audio_pts_nanos)) {
        const uint64_t target =
            audio_pts_nanos + VIDEO_AUDIO_PRESENT_LEAD_NS;
        if (frame_pts_nanos <= target) {
            break;
        }

        const double now = monotonic_seconds();
        if (now >= wait_deadline) {
            *wait_cap_reached = true;
            break;
        }

        uint64_t wait_nanos = frame_pts_nanos - target;
        const uint64_t remaining_nanos =
            (uint64_t)((wait_deadline - now) * 1000000000.0);
        if (wait_nanos > remaining_nanos) {
            wait_nanos = remaining_nanos;
        }
        if (wait_nanos > 2000000ULL) {
            wait_nanos = 2000000ULL;
        }
        if (wait_nanos < 100000ULL) {
            wait_nanos = 100000ULL;
        }

        struct timespec delay = {
            .tv_sec = 0,
            .tv_nsec = (long)wait_nanos,
        };
        while (nanosleep(&delay, &delay) != 0 &&
               errno == EINTR && !stop_requested) {
        }
    }

    *waited_ms =
        (monotonic_seconds() - wait_start) * 1000.0;

    if (idisplay_audio_sink_master_pts(
            audio_sink, &audio_pts_nanos)) {
        return (
            (double)((int64_t)frame_pts_nanos -
                     (int64_t)audio_pts_nanos)) /
            1000000.0;
    }
    return 0.0;
}

static void timing_add(struct timing_stat *stat, double milliseconds)
{
    stat->count += 1;
    stat->sum_ms += milliseconds;
    if (milliseconds > stat->max_ms) {
        stat->max_ms = milliseconds;
    }
}

static double timing_mean(const struct timing_stat *stat)
{
    return stat->count == 0 ? 0.0 : stat->sum_ms / (double)stat->count;
}

static int create_listener(const char *bind_address)
{
    char host[NI_MAXHOST];
    char service[NI_MAXSERV];
    if (split_bind_target(bind_address, host, sizeof(host),
                          service, sizeof(service)) != 0) {
        fprintf(stderr,
                "invalid --bind value %s; expected [IPv6%%scope]:PORT\n",
                bind_address);
        return -1;
    }

    struct addrinfo hints = {
        .ai_family = AF_INET6,
        .ai_socktype = SOCK_STREAM,
        .ai_protocol = IPPROTO_TCP,
        .ai_flags = AI_NUMERICHOST | AI_NUMERICSERV,
    };
    struct addrinfo *addresses = NULL;
    const int resolve_result =
        getaddrinfo(host, service, &hints, &addresses);
    if (resolve_result != 0) {
        fprintf(stderr, "invalid --bind value %s: %s\n",
                bind_address, gai_strerror(resolve_result));
        return -1;
    }

    int fd = -1;
    for (struct addrinfo *candidate = addresses;
         candidate != NULL;
         candidate = candidate->ai_next) {
        if (candidate->ai_family != AF_INET6) {
            continue;
        }

        fd = socket(candidate->ai_family,
                    SOCK_STREAM | SOCK_CLOEXEC, IPPROTO_TCP);
        if (fd < 0) {
            continue;
        }

        int reuse = 1;
        if (setsockopt(fd, SOL_SOCKET, SO_REUSEADDR,
                       &reuse, sizeof(reuse)) != 0) {
            perror("setsockopt(SO_REUSEADDR)");
            close(fd);
            fd = -1;
            continue;
        }

        int v6only = 1;
        if (setsockopt(fd, IPPROTO_IPV6, IPV6_V6ONLY,
                       &v6only, sizeof(v6only)) != 0) {
            perror("setsockopt(IPV6_V6ONLY)");
            close(fd);
            fd = -1;
            continue;
        }

        if (bind(fd, candidate->ai_addr, candidate->ai_addrlen) != 0) {
            fprintf(stderr, "failed to bind %s: %s\n",
                    bind_address, strerror(errno));
            close(fd);
            fd = -1;
            continue;
        }

        if (listen(fd, 1) != 0) {
            perror("listen");
            close(fd);
            fd = -1;
            continue;
        }

        break;
    }

    freeaddrinfo(addresses);
    return fd;
}

static int receive_exact(int fd, void *buffer, size_t length)
{
    uint8_t *bytes = buffer;
    size_t offset = 0;

    while (offset < length) {
        const ssize_t received = recv(fd, bytes + offset, length - offset, 0);
        if (received > 0) {
            offset += (size_t)received;
            continue;
        }
        if (received == 0) {
            return offset == 0 ? 0 : -2;
        }
        if (errno == EINTR && stop_requested) {
            return -3;
        }
        if (errno == EINTR) {
            continue;
        }
        return -1;
    }

    return 1;
}


static int frame_mailbox_init(struct frame_mailbox *mailbox, int client_fd)
{
    memset(mailbox, 0, sizeof(*mailbox));
    mailbox->client_fd = client_fd;

    if (pthread_mutex_init(&mailbox->mutex, NULL) != 0) {
        return -1;
    }
    if (pthread_cond_init(&mailbox->ready, NULL) != 0) {
        pthread_mutex_destroy(&mailbox->mutex);
        return -1;
    }
    if (pthread_cond_init(&mailbox->free_slot, NULL) != 0) {
        pthread_cond_destroy(&mailbox->ready);
        pthread_mutex_destroy(&mailbox->mutex);
        return -1;
    }

    for (size_t i = 0; i < FRAME_MAILBOX_SLOTS; ++i) {
        /* Room for a full 10-bit frame. A 4:2:2 session only touches the
         * first half, so its pages stay untouched. */
        mailbox->slots[i].plane_y = malloc(FRAME_MAX_BYTES);
        mailbox->slots[i].state = FRAME_SLOT_FREE;
        if (mailbox->slots[i].plane_y == NULL) {
            for (size_t j = 0; j <= i; ++j) {
                free(mailbox->slots[j].plane_y);
            }
            pthread_cond_destroy(&mailbox->free_slot);
            pthread_cond_destroy(&mailbox->ready);
            pthread_mutex_destroy(&mailbox->mutex);
            return -1;
        }
    }

    return 0;
}

static void frame_mailbox_destroy(struct frame_mailbox *mailbox)
{
    for (size_t i = 0; i < FRAME_MAILBOX_SLOTS; ++i) {
        free(mailbox->slots[i].plane_y);
    }
    pthread_cond_destroy(&mailbox->free_slot);
    pthread_cond_destroy(&mailbox->ready);
    pthread_mutex_destroy(&mailbox->mutex);
}

static void frame_mailbox_close(struct frame_mailbox *mailbox, bool failed)
{
    pthread_mutex_lock(&mailbox->mutex);
    mailbox->closed = true;
    mailbox->failed = mailbox->failed || failed;
    pthread_cond_broadcast(&mailbox->ready);
    pthread_cond_broadcast(&mailbox->free_slot);
    pthread_mutex_unlock(&mailbox->mutex);
}

static struct frame_slot *frame_mailbox_begin_receive(
    struct frame_mailbox *mailbox)
{
    pthread_mutex_lock(&mailbox->mutex);

    struct frame_slot *slot = NULL;
    while (slot == NULL && !mailbox->closed && !stop_requested) {
        for (size_t i = 0; i < FRAME_MAILBOX_SLOTS; ++i) {
            if (mailbox->slots[i].state == FRAME_SLOT_FREE) {
                slot = &mailbox->slots[i];
                slot->state = FRAME_SLOT_RECEIVING;
                break;
            }
        }

        if (slot == NULL) {
            struct timespec deadline;
            if (clock_gettime(CLOCK_REALTIME, &deadline) != 0) {
                break;
            }
            deadline.tv_nsec += 100000000L;
            if (deadline.tv_nsec >= 1000000000L) {
                deadline.tv_sec += 1;
                deadline.tv_nsec -= 1000000000L;
            }
            (void)pthread_cond_timedwait(
                &mailbox->free_slot, &mailbox->mutex, &deadline);
        }
    }

    pthread_mutex_unlock(&mailbox->mutex);
    return slot;
}

static void frame_mailbox_cancel_receive(struct frame_mailbox *mailbox,
                                         struct frame_slot *slot)
{
    pthread_mutex_lock(&mailbox->mutex);
    if (slot != NULL && slot->state == FRAME_SLOT_RECEIVING) {
        slot->state = FRAME_SLOT_FREE;
        pthread_cond_signal(&mailbox->free_slot);
    }
    pthread_mutex_unlock(&mailbox->mutex);
}

static int frame_slot_index(const struct frame_mailbox *mailbox,
                            const struct frame_slot *slot)
{
    for (size_t i = 0; i < FRAME_MAILBOX_SLOTS; ++i) {
        if (&mailbox->slots[i] == slot) {
            return (int)i;
        }
    }

    return -1;
}

static int frame_mailbox_publish(struct frame_mailbox *mailbox,
                                 struct frame_slot *slot,
                                 double receive_ms)
{
    pthread_mutex_lock(&mailbox->mutex);

    const int slot_index = frame_slot_index(mailbox, slot);
    if (slot_index < 0 || slot->state != FRAME_SLOT_RECEIVING) {
        pthread_mutex_unlock(&mailbox->mutex);
        return -1;
    }

    if (mailbox->have_previous_received_id) {
        if (slot->header.frame_id != mailbox->previous_received_id + 1u) {
            mailbox->transport_sequence_errors += 1u;
        }
    } else {
        if (slot->header.frame_id != 0u) {
            mailbox->transport_sequence_errors += 1u;
        }
        mailbox->first_pts_nanos = slot->header.pts_nanos;
        mailbox->have_previous_received_id = true;
    }

    mailbox->previous_received_id = slot->header.frame_id;
    mailbox->last_pts_nanos = slot->header.pts_nanos;
    mailbox->received_frames += 1u;
    if (slot->header.rect_count == 0u) {
        mailbox->received_full_frames += 1u;
    } else {
        mailbox->received_delta_frames += 1u;
        mailbox->received_delta_rects += slot->header.rect_count;
    }
    timing_add(&mailbox->receive, receive_ms);
    slot->receive_ms = receive_ms;
    slot->received_at = monotonic_seconds();
    slot->arrival_gap = mailbox->last_received_at > 0.0
        ? slot->received_at - mailbox->last_received_at
        : 0.0;
    mailbox->last_received_at = slot->received_at;

    if (mailbox->ready_count >= FRAME_MAILBOX_SLOTS) {
        pthread_mutex_unlock(&mailbox->mutex);
        return -1;
    }

    slot->state = FRAME_SLOT_READY;
    mailbox->ready_queue[mailbox->ready_tail] = slot_index;
    mailbox->ready_tail =
        (mailbox->ready_tail + 1u) % FRAME_MAILBOX_SLOTS;
    mailbox->ready_count += 1u;
    if (mailbox->ready_count > mailbox->max_ready_count) {
        mailbox->max_ready_count = mailbox->ready_count;
    }

    pthread_cond_signal(&mailbox->ready);
    pthread_mutex_unlock(&mailbox->mutex);
    return 0;
}

/* The next update to show. With `idle` set, returns NULL and sets *idle
 * after one 100 ms wait without an update, so the caller can act on panel
 * changes while the picture stands still. */
static struct frame_slot *frame_mailbox_acquire_next(
    struct frame_mailbox *mailbox, bool *idle)
{
    pthread_mutex_lock(&mailbox->mutex);

    while (mailbox->ready_count == 0u &&
           !mailbox->closed && !stop_requested) {
        if (idle != NULL && *idle) {
            break;
        }
        struct timespec deadline;
        if (clock_gettime(CLOCK_REALTIME, &deadline) != 0) {
            pthread_mutex_unlock(&mailbox->mutex);
            return NULL;
        }

        deadline.tv_nsec += 100000000L;
        if (deadline.tv_nsec >= 1000000000L) {
            deadline.tv_sec += 1;
            deadline.tv_nsec -= 1000000000L;
        }

        if (pthread_cond_timedwait(&mailbox->ready, &mailbox->mutex,
                                   &deadline) == ETIMEDOUT &&
            idle != NULL) {
            *idle = true;
        }
    }

    struct frame_slot *slot = NULL;
    if (mailbox->ready_count > 0u) {
        if (idle != NULL) {
            *idle = false;
        }
        const int slot_index = mailbox->ready_queue[mailbox->ready_head];
        mailbox->ready_head =
            (mailbox->ready_head + 1u) % FRAME_MAILBOX_SLOTS;
        mailbox->ready_count -= 1u;
        slot = &mailbox->slots[(size_t)slot_index];
        slot->state = FRAME_SLOT_DISPLAY;
    }

    pthread_mutex_unlock(&mailbox->mutex);
    return slot;
}

static bool frame_mailbox_has_ready(struct frame_mailbox *mailbox)
{
    pthread_mutex_lock(&mailbox->mutex);
    const bool has_ready = mailbox->ready_count > 0u;
    pthread_mutex_unlock(&mailbox->mutex);
    return has_ready;
}

/* Waits for a ready frame until the monotonic time `until`. */
static bool frame_mailbox_wait_ready_until(struct frame_mailbox *mailbox,
                                           double until)
{
    pthread_mutex_lock(&mailbox->mutex);
    while (mailbox->ready_count == 0u &&
           !mailbox->closed && !stop_requested) {
        const double remaining = until - monotonic_seconds();
        struct timespec deadline;
        if (remaining <= 0.0 ||
            clock_gettime(CLOCK_REALTIME, &deadline) != 0) {
            break;
        }
        const long long nanos = (long long)(remaining * 1000000000.0);
        deadline.tv_sec += (time_t)(nanos / 1000000000LL);
        deadline.tv_nsec += (long)(nanos % 1000000000LL);
        if (deadline.tv_nsec >= 1000000000L) {
            deadline.tv_sec += 1;
            deadline.tv_nsec -= 1000000000L;
        }
        (void)pthread_cond_timedwait(&mailbox->ready, &mailbox->mutex,
                                     &deadline);
    }
    const bool ready = mailbox->ready_count > 0u;
    pthread_mutex_unlock(&mailbox->mutex);
    return ready;
}

/* The payload size of the frame next in line. False when none is ready. */
static bool frame_mailbox_next_ready_bytes(struct frame_mailbox *mailbox,
                                           uint32_t *bytes)
{
    pthread_mutex_lock(&mailbox->mutex);
    const bool ready = mailbox->ready_count > 0u;
    if (ready) {
        const int slot_index = mailbox->ready_queue[mailbox->ready_head];
        *bytes = mailbox->slots[(size_t)slot_index].header.size_y;
    }
    pthread_mutex_unlock(&mailbox->mutex);
    return ready;
}

static void frame_mailbox_release_display(struct frame_mailbox *mailbox,
                                          struct frame_slot *slot)
{
    pthread_mutex_lock(&mailbox->mutex);
    if (slot != NULL && slot->state == FRAME_SLOT_DISPLAY) {
        slot->state = FRAME_SLOT_FREE;
        pthread_cond_signal(&mailbox->free_slot);
    }
    pthread_mutex_unlock(&mailbox->mutex);
}

static void present_cursor(struct frame_mailbox *mailbox)
{
    if (mailbox->cursor_visible) {
        idisplay_cursor_show(mailbox->cursor, mailbox->crtc_id,
                              (int)mailbox->cursor_x, (int)mailbox->cursor_y);
    } else {
        idisplay_cursor_hide(mailbox->cursor, mailbox->crtc_id);
    }
}

static void receive_cursor(struct frame_mailbox *mailbox,
                           const struct ids_cursor_record *cursor)
{
    pthread_mutex_lock(&mailbox->mutex);
    mailbox->cursor_x = cursor->x;
    mailbox->cursor_y = cursor->y;
    mailbox->cursor_visible = cursor->visible
        && mailbox->cursor_x < IDISPLAY_WIDTH
        && mailbox->cursor_y < IDISPLAY_HEIGHT;
    if (mailbox->cursor_ready) present_cursor(mailbox);
    pthread_mutex_unlock(&mailbox->mutex);
}

static void *receiver_thread_main(void *data)
{
    struct frame_mailbox *mailbox = data;

    while (!stop_requested) {
        const double slot_wait_start = monotonic_seconds();
        struct frame_slot *slot = frame_mailbox_begin_receive(mailbox);
        const double slot_wait_end = monotonic_seconds();
        timing_add(
            &mailbox->free_slot_wait,
            (slot_wait_end - slot_wait_start) * 1000.0
        );
        if (slot == NULL) {
            pthread_mutex_lock(&mailbox->mutex);
            const bool closed = mailbox->closed;
            pthread_mutex_unlock(&mailbox->mutex);

            if (stop_requested || closed) {
                frame_mailbox_close(mailbox, false);
                return NULL;
            }

            fprintf(stderr,
                    "frame mailbox failed while waiting for a free slot\n");
            frame_mailbox_close(mailbox, true);
            return NULL;
        }

        uint8_t raw_header[FRAME_HEADER_SIZE];
        const int header_result =
            receive_exact(mailbox->client_fd, raw_header, sizeof(raw_header));
        if (header_result == 0) {
            frame_mailbox_cancel_receive(mailbox, slot);
            frame_mailbox_close(mailbox, false);
            return NULL;
        }
        if (header_result == -3 && stop_requested) {
            frame_mailbox_cancel_receive(mailbox, slot);
            frame_mailbox_close(mailbox, false);
            return NULL;
        }
        if (header_result != 1) {
            fprintf(stderr, "failed to receive complete frame header\n");
            frame_mailbox_cancel_receive(mailbox, slot);
            frame_mailbox_close(mailbox, true);
            return NULL;
        }

        uint8_t stop_reason;
        struct ids_cursor_record cursor;
        if (ids_stop_record_decode(raw_header, &stop_reason) == IDS_RECORD_OK) {
            mailbox->stop_message = stop_message(stop_reason);
            frame_mailbox_cancel_receive(mailbox, slot);
            frame_mailbox_close(mailbox, false);
            return NULL;
        }
        if (ids_cursor_record_decode(raw_header, &cursor) == IDS_RECORD_OK) {
            receive_cursor(mailbox, &cursor);
            frame_mailbox_cancel_receive(mailbox, slot);
            continue;
        }

        if (parse_frame_header(raw_header, &slot->header) != 0) {
            frame_mailbox_cancel_receive(mailbox, slot);
            frame_mailbox_close(mailbox, true);
            return NULL;
        }

        /* Deltas build on the frames before them, so a session cannot
         * switch layout halfway. */
        if (mailbox->session_fourcc == 0u) {
            mailbox->session_fourcc = slot->header.fourcc;
            printf("session pixel format: %s\n",
                   frame_format_name(slot->header.fourcc));
            fflush(stdout);
        } else if (slot->header.fourcc != mailbox->session_fourcc) {
            fprintf(stderr, "frame format changed mid-session: %s to %s\n",
                    frame_format_name(mailbox->session_fourcc),
                    frame_format_name(slot->header.fourcc));
            frame_mailbox_cancel_receive(mailbox, slot);
            frame_mailbox_close(mailbox, true);
            return NULL;
        }

        const double receive_start = monotonic_seconds();

        if (slot->header.rect_count > 0u) {
            uint8_t raw_rects[
                FRAME_MAX_RECTS * FRAME_RECT_DESCRIPTOR_SIZE
            ];
            const size_t rect_bytes =
                (size_t)slot->header.rect_count *
                FRAME_RECT_DESCRIPTOR_SIZE;
            if (receive_exact(mailbox->client_fd, raw_rects,
                              rect_bytes) != 1 ||
                parse_frame_rects(raw_rects, &slot->header,
                                  slot->rects) != 0) {
                if (!stop_requested) {
                    fprintf(stderr,
                            "failed to receive/parse delta descriptors\n");
                }
                frame_mailbox_cancel_receive(mailbox, slot);
                frame_mailbox_close(mailbox, !stop_requested);
                return NULL;
            }
        }

        if (receive_exact(mailbox->client_fd, slot->plane_y,
                          slot->header.size_y) != 1) {
            if (!stop_requested) {
                fprintf(stderr, "failed to receive complete frame payload\n");
            }
            frame_mailbox_cancel_receive(mailbox, slot);
            frame_mailbox_close(mailbox, !stop_requested);
            return NULL;
        }
        const double receive_end = monotonic_seconds();
        const double receive_ms =
            (receive_end - receive_start) * 1000.0;

        if (receive_ms > 16.667) {
            const uint64_t payload_bytes =
                (uint64_t)slot->header.size_y +
                (uint64_t)slot->header.rect_count *
                    FRAME_RECT_DESCRIPTOR_SIZE;
            const double receive_gbps =
                receive_ms > 0.0
                    ? (double)payload_bytes * 8.0 / receive_ms / 1000000.0
                    : 0.0;
            fprintf(stderr,
                    "slow receive pipeline: frame=%llu type=%s rects=%u "
                    "bytes=%.2fMiB receive=%.3fms rate=%.2fGb/s\n",
                    (unsigned long long)slot->header.frame_id,
                    slot->header.rect_count == 0u ? "FULL" : "DELTA",
                    slot->header.rect_count,
                    (double)payload_bytes / (1024.0 * 1024.0),
                    receive_ms,
                    receive_gbps);
        }

        if (frame_mailbox_publish(
                mailbox, slot, receive_ms) != 0) {
            fprintf(stderr, "failed to publish received frame\n");
            frame_mailbox_cancel_receive(mailbox, slot);
            frame_mailbox_close(mailbox, true);
            return NULL;
        }
    }

    frame_mailbox_close(mailbox, false);
    return NULL;
}

static GLuint compile_shader(GLenum type, const char *source)
{
    const GLuint shader = glCreateShader(type);
    if (shader == 0) {
        return 0;
    }

    glShaderSource(shader, 1, &source, NULL);
    glCompileShader(shader);

    GLint compiled = GL_FALSE;
    glGetShaderiv(shader, GL_COMPILE_STATUS, &compiled);
    if (compiled == GL_TRUE) {
        return shader;
    }

    GLint length = 0;
    glGetShaderiv(shader, GL_INFO_LOG_LENGTH, &length);
    if (length > 1) {
        char *log = malloc((size_t)length);
        if (log != NULL) {
            glGetShaderInfoLog(shader, length, NULL, log);
            fprintf(stderr, "shader compile failed: %s\n", log);
            free(log);
        }
    }

    glDeleteShader(shader);
    return 0;
}

static GLuint create_program(const char *fragment_source)
{
    static const char *vertex_source =
        "attribute vec2 a_position;\n"
        "attribute vec2 a_texcoord;\n"
        "varying vec2 v_texcoord;\n"
        "void main() {\n"
        "  gl_Position = vec4(a_position, 0.0, 1.0);\n"
        "  v_texcoord = a_texcoord;\n"
        "}\n";

    const GLuint vertex = compile_shader(GL_VERTEX_SHADER, vertex_source);
    if (vertex == 0) {
        return 0;
    }

    const GLuint fragment = compile_shader(GL_FRAGMENT_SHADER, fragment_source);
    if (fragment == 0) {
        glDeleteShader(vertex);
        return 0;
    }

    const GLuint program = glCreateProgram();
    if (program == 0) {
        glDeleteShader(fragment);
        glDeleteShader(vertex);
        return 0;
    }

    glAttachShader(program, vertex);
    glAttachShader(program, fragment);
    glBindAttribLocation(program, 0, "a_position");
    glBindAttribLocation(program, 1, "a_texcoord");
    glLinkProgram(program);

    glDeleteShader(fragment);
    glDeleteShader(vertex);

    GLint linked = GL_FALSE;
    glGetProgramiv(program, GL_LINK_STATUS, &linked);
    if (linked == GL_TRUE) {
        return program;
    }

    GLint length = 0;
    glGetProgramiv(program, GL_INFO_LOG_LENGTH, &length);
    if (length > 1) {
        char *log = malloc((size_t)length);
        if (log != NULL) {
            glGetProgramInfoLog(program, length, NULL, log);
            fprintf(stderr, "program link failed: %s\n", log);
            free(log);
        }
    }

    glDeleteProgram(program);
    return 0;
}

static GLuint create_yuv422_program(void)
{
    static const char *fragment_source =
        "precision highp float;\n"
        "uniform sampler2D u_packed422;\n"
        "uniform float u_brightness;\n"
        "uniform vec3 u_tint;\n"
        "varying vec2 v_texcoord;\n"
        "void main() {\n"
        "  float pixel_x = floor(gl_FragCoord.x);\n"
        "  float pair_x = floor(pixel_x * 0.5);\n"
        "  float sample_x = (pair_x + 0.5) / 2560.0;\n"
        "  vec4 yuv_pair = texture2D(u_packed422, vec2(sample_x, v_texcoord.y));\n"
        "  float y = mod(pixel_x, 2.0) < 1.0 ? yuv_pair.r : yuv_pair.b;\n"
        "  float u = yuv_pair.g - 0.5;\n"
        "  float v = yuv_pair.a - 0.5;\n"
        "  vec3 rgb;\n"
        "  rgb.r = y + 1.5748 * v;\n"
        "  rgb.g = y - 0.187324 * u - 0.468124 * v;\n"
        "  rgb.b = y + 1.8556 * u;\n"
        "  gl_FragColor = vec4(clamp(rgb, 0.0, 1.0) * u_brightness * u_tint, 1.0);\n"
        "}\n";

    return create_program(fragment_source);
}

/*
 * l10r frames arrive as one little-endian word a pixel: blue in bits 0-9,
 * green in 10-19, red in 20-29. GLES 2 has no 10-bit texture upload, so the
 * words go up as RGBA8 bytes and the shader puts the channels back together.
 * Every value here is an integer below 1024, exact in highp float.
 */
static GLuint create_rgb10_program(void)
{
    static const char *fragment_source =
        "precision highp float;\n"
        "uniform sampler2D u_rgb10;\n"
        "uniform float u_brightness;\n"
        "uniform vec3 u_tint;\n"
        "varying vec2 v_texcoord;\n"
        "void main() {\n"
        "  float sample_x = (floor(gl_FragCoord.x) + 0.5) / 5120.0;\n"
        "  vec4 b = floor(texture2D(u_rgb10, vec2(sample_x, v_texcoord.y))"
        " * 255.0 + 0.5);\n"
        "  float blue = b.r + mod(b.g, 4.0) * 256.0;\n"
        "  float green = floor(b.g / 4.0) + mod(b.b, 16.0) * 64.0;\n"
        "  float red = floor(b.b / 16.0) + mod(b.a, 64.0) * 16.0;\n"
        "  vec3 rgb = vec3(red, green, blue) / 1023.0;\n"
        "  gl_FragColor = vec4(rgb * u_brightness * u_tint, 1.0);\n"
        "}\n";

    return create_program(fragment_source);
}

static int choose_egl_config(EGLDisplay display, uint32_t format,
                             EGLConfig *config_out)
{
    const EGLint bits = format == GBM_FORMAT_XRGB2101010 ? 10 : 8;
    const EGLint attributes[] = {
        EGL_SURFACE_TYPE, EGL_WINDOW_BIT,
        EGL_RENDERABLE_TYPE, EGL_OPENGL_ES2_BIT,
        EGL_RED_SIZE, bits,
        EGL_GREEN_SIZE, bits,
        EGL_BLUE_SIZE, bits,
        EGL_ALPHA_SIZE, 0,
        EGL_NONE,
    };

    EGLint config_count = 0;
    if (!eglGetConfigs(display, NULL, 0, &config_count) || config_count <= 0) {
        return -1;
    }

    EGLConfig *configs = calloc((size_t)config_count, sizeof(*configs));
    if (configs == NULL) {
        return -1;
    }

    EGLint matched = 0;
    if (!eglChooseConfig(display, attributes, configs, config_count, &matched) ||
        matched <= 0) {
        free(configs);
        return -1;
    }

    int result = -1;
    for (EGLint i = 0; i < matched; ++i) {
        EGLint visual_id = 0;
        if (eglGetConfigAttrib(display, configs[i], EGL_NATIVE_VISUAL_ID,
                               &visual_id) &&
            (uint32_t)visual_id == format) {
            *config_out = configs[i];
            result = 0;
            break;
        }
    }

    free(configs);
    return result;
}

static void drm_fb_destroy_callback(struct gbm_bo *bo, void *data)
{
    struct drm_fb *framebuffer = data;
    if (framebuffer == NULL) {
        return;
    }

    const int fd = gbm_device_get_fd(gbm_bo_get_device(bo));
    if (framebuffer->fb_id != 0) {
        (void)drmModeRmFB(fd, framebuffer->fb_id);
    }
    free(framebuffer);
}

static struct drm_fb *framebuffer_for_bo(struct gbm_bo *bo)
{
    struct drm_fb *framebuffer = gbm_bo_get_user_data(bo);
    if (framebuffer != NULL) {
        return framebuffer;
    }

    framebuffer = calloc(1, sizeof(*framebuffer));
    if (framebuffer == NULL) {
        return NULL;
    }

    const int fd = gbm_device_get_fd(gbm_bo_get_device(bo));
    const uint32_t width = gbm_bo_get_width(bo);
    const uint32_t height = gbm_bo_get_height(bo);
    const uint32_t format = gbm_bo_get_format(bo);
    const uint32_t handle = gbm_bo_get_handle(bo).u32;
    const uint32_t stride = gbm_bo_get_stride(bo);
    const uint64_t modifier = gbm_bo_get_modifier(bo);

    const uint32_t handles[4] = {handle, 0, 0, 0};
    const uint32_t pitches[4] = {stride, 0, 0, 0};
    const uint32_t offsets[4] = {0, 0, 0, 0};
    const uint64_t modifiers[4] = {modifier, 0, 0, 0};

    int result = -1;
    if (modifier != DRM_FORMAT_MOD_INVALID &&
        modifier != DRM_FORMAT_MOD_LINEAR) {
        result = drmModeAddFB2WithModifiers(
            fd, width, height, format, handles, pitches, offsets, modifiers,
            &framebuffer->fb_id, DRM_MODE_FB_MODIFIERS);
    }

    if (result != 0) {
        result = drmModeAddFB2(fd, width, height, format, handles, pitches,
                               offsets, &framebuffer->fb_id, 0);
    }

    if (result != 0) {
        fprintf(stderr, "failed to create KMS framebuffer: %s\n",
                strerror(errno));
        free(framebuffer);
        return NULL;
    }

    gbm_bo_set_user_data(bo, framebuffer, drm_fb_destroy_callback);
    return framebuffer;
}

/*
 * rgb10_frames builds the l10r program and texture. deep_scanout then asks
 * for a 10-bit scanout buffer; without one (no EGL config, no GBM surface)
 * the 10-bit frames are shown on the usual 8-bit buffer.
 */
static int renderer_init(struct renderer *renderer, int drm_fd,
                         const struct idisplay_scanout_target *target,
                         bool rgb10_frames, bool deep_scanout)
{
    memset(renderer, 0, sizeof(*renderer));
    renderer->brightness_fd = -1;
    renderer->drm_fd = drm_fd;
    renderer->target = target;
    renderer->egl_display = EGL_NO_DISPLAY;
    renderer->egl_context = EGL_NO_CONTEXT;
    renderer->egl_surface = EGL_NO_SURFACE;

    renderer->gbm_device = gbm_create_device(drm_fd);
    if (renderer->gbm_device == NULL) {
        fprintf(stderr, "gbm_create_device failed\n");
        return -1;
    }

    PFNEGLGETPLATFORMDISPLAYEXTPROC get_platform_display =
        (PFNEGLGETPLATFORMDISPLAYEXTPROC)
            eglGetProcAddress("eglGetPlatformDisplayEXT");

    if (get_platform_display != NULL) {
        renderer->egl_display = get_platform_display(
            EGL_PLATFORM_GBM_KHR, renderer->gbm_device, NULL);
    } else {
        renderer->egl_display =
            eglGetDisplay((EGLNativeDisplayType)renderer->gbm_device);
    }

    if (renderer->egl_display == EGL_NO_DISPLAY) {
        fprintf(stderr, "failed to get EGL display for GBM\n");
        return -1;
    }

    EGLint egl_major = 0;
    EGLint egl_minor = 0;
    if (!eglInitialize(renderer->egl_display, &egl_major, &egl_minor)) {
        fprintf(stderr, "eglInitialize failed: 0x%04x\n",
                (unsigned)eglGetError());
        return -1;
    }

    if (!eglBindAPI(EGL_OPENGL_ES_API)) {
        fprintf(stderr, "eglBindAPI(EGL_OPENGL_ES_API) failed\n");
        return -1;
    }

    renderer->rgb10_frames = rgb10_frames;
    renderer->scanout_format = GBM_FORMAT_XRGB8888;
    if (rgb10_frames && deep_scanout) {
        if (choose_egl_config(renderer->egl_display, GBM_FORMAT_XRGB2101010,
                              &renderer->egl_config) != 0) {
            fputs("no EGL XRGB2101010 window config; "
                  "10-bit frames go to an 8-bit scanout\n", stderr);
        } else {
            renderer->gbm_surface = gbm_surface_create(
                renderer->gbm_device, IDISPLAY_WIDTH, IDISPLAY_HEIGHT,
                GBM_FORMAT_XRGB2101010,
                GBM_BO_USE_SCANOUT | GBM_BO_USE_RENDERING);
            if (renderer->gbm_surface != NULL) {
                renderer->scanout_format = GBM_FORMAT_XRGB2101010;
            } else {
                fputs("no XRGB2101010 GBM surface; "
                      "10-bit frames go to an 8-bit scanout\n", stderr);
            }
        }
    }

    if (renderer->gbm_surface == NULL) {
        renderer->gbm_surface = gbm_surface_create(
            renderer->gbm_device, IDISPLAY_WIDTH, IDISPLAY_HEIGHT,
            GBM_FORMAT_XRGB8888, GBM_BO_USE_SCANOUT | GBM_BO_USE_RENDERING);
        if (renderer->gbm_surface == NULL) {
            fprintf(stderr, "gbm_surface_create failed\n");
            return -1;
        }
        if (choose_egl_config(renderer->egl_display, GBM_FORMAT_XRGB8888,
                              &renderer->egl_config) != 0) {
            fprintf(stderr, "no EGL XRGB8888 window config found\n");
            return -1;
        }
    }

    const EGLint context_attributes[] = {
        EGL_CONTEXT_CLIENT_VERSION, 2,
        EGL_NONE,
    };
    renderer->egl_context = eglCreateContext(
        renderer->egl_display, renderer->egl_config, EGL_NO_CONTEXT,
        context_attributes);
    if (renderer->egl_context == EGL_NO_CONTEXT) {
        fprintf(stderr, "eglCreateContext failed: 0x%04x\n",
                (unsigned)eglGetError());
        return -1;
    }

    renderer->egl_surface = eglCreateWindowSurface(
        renderer->egl_display, renderer->egl_config,
        (EGLNativeWindowType)renderer->gbm_surface, NULL);
    if (renderer->egl_surface == EGL_NO_SURFACE) {
        fprintf(stderr, "eglCreateWindowSurface failed: 0x%04x\n",
                (unsigned)eglGetError());
        return -1;
    }

    if (!eglMakeCurrent(renderer->egl_display, renderer->egl_surface,
                        renderer->egl_surface, renderer->egl_context)) {
        fprintf(stderr, "eglMakeCurrent failed: 0x%04x\n",
                (unsigned)eglGetError());
        return -1;
    }

    const char *egl_extensions =
        eglQueryString(renderer->egl_display, EGL_EXTENSIONS);
    renderer->has_buffer_age =
        extension_list_contains(egl_extensions, "EGL_EXT_buffer_age");

    (void)eglSwapInterval(renderer->egl_display, 0);

    GLint max_texture_size = 0;
    glGetIntegerv(GL_MAX_TEXTURE_SIZE, &max_texture_size);
    if (max_texture_size < (GLint)IDISPLAY_WIDTH) {
        fprintf(stderr,
                "GL_MAX_TEXTURE_SIZE=%d is below required width %u\n",
                max_texture_size, IDISPLAY_WIDTH);
        return -1;
    }

    renderer->program_yuv422 = create_yuv422_program();
    if (renderer->program_yuv422 == 0) {
        return -1;
    }

    renderer->uniform_yuv422 =
        glGetUniformLocation(renderer->program_yuv422, "u_packed422");
    renderer->uniform_brightness_yuv422 =
        glGetUniformLocation(renderer->program_yuv422, "u_brightness");
    renderer->uniform_tint_yuv422 =
        glGetUniformLocation(renderer->program_yuv422, "u_tint");
    if (renderer->uniform_yuv422 < 0 ||
        renderer->uniform_brightness_yuv422 < 0 ||
        renderer->uniform_tint_yuv422 < 0) {
        fprintf(stderr, "failed to resolve shader uniforms\n");
        return -1;
    }

    /*
     * Texture row zero is the top of the ScreenCaptureKit image. OpenGL's
     * framebuffer origin is bottom-left, so the bottom vertices sample v=1
     * and the top vertices sample v=0.
     */
    static const GLfloat vertices[] = {
        -1.0f, -1.0f, 0.0f, 1.0f,
         1.0f, -1.0f, 1.0f, 1.0f,
        -1.0f,  1.0f, 0.0f, 0.0f,
         1.0f,  1.0f, 1.0f, 0.0f,
    };

    glGenBuffers(1, &renderer->vertex_buffer);
    glBindBuffer(GL_ARRAY_BUFFER, renderer->vertex_buffer);
    glBufferData(GL_ARRAY_BUFFER, (GLsizeiptr)sizeof(vertices), vertices,
                 GL_STATIC_DRAW);

    glGenTextures(1, &renderer->texture_yuv422);
    glActiveTexture(GL_TEXTURE2);
    glBindTexture(GL_TEXTURE_2D, renderer->texture_yuv422);
    glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MIN_FILTER, GL_NEAREST);
    glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MAG_FILTER, GL_NEAREST);
    glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_S, GL_CLAMP_TO_EDGE);
    glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_T, GL_CLAMP_TO_EDGE);
    glTexImage2D(GL_TEXTURE_2D, 0, GL_RGBA,
                 (GLsizei)(IDISPLAY_WIDTH / 2u),
                 (GLsizei)IDISPLAY_HEIGHT, 0,
                 GL_RGBA, GL_UNSIGNED_BYTE, NULL);

    if (rgb10_frames) {
        renderer->program_rgb10 = create_rgb10_program();
        if (renderer->program_rgb10 == 0) {
            return -1;
        }
        renderer->uniform_rgb10 =
            glGetUniformLocation(renderer->program_rgb10, "u_rgb10");
        renderer->uniform_brightness_rgb10 =
            glGetUniformLocation(renderer->program_rgb10, "u_brightness");
        renderer->uniform_tint_rgb10 =
            glGetUniformLocation(renderer->program_rgb10, "u_tint");
        if (renderer->uniform_rgb10 < 0 ||
            renderer->uniform_brightness_rgb10 < 0 ||
            renderer->uniform_tint_rgb10 < 0) {
            fprintf(stderr, "failed to resolve 10-bit shader uniforms\n");
            return -1;
        }

        glGenTextures(1, &renderer->texture_rgb10);
        glActiveTexture(GL_TEXTURE3);
        glBindTexture(GL_TEXTURE_2D, renderer->texture_rgb10);
        glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MIN_FILTER, GL_NEAREST);
        glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MAG_FILTER, GL_NEAREST);
        glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_S, GL_CLAMP_TO_EDGE);
        glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_T, GL_CLAMP_TO_EDGE);
        glTexImage2D(GL_TEXTURE_2D, 0, GL_RGBA,
                     (GLsizei)IDISPLAY_WIDTH, (GLsizei)IDISPLAY_HEIGHT, 0,
                     GL_RGBA, GL_UNSIGNED_BYTE, NULL);
    }

    if (glGetError() != GL_NO_ERROR) {
        fprintf(stderr, "OpenGL texture setup failed\n");
        return -1;
    }

    printf("EGL: %d.%d, vendor=%s\n",
           egl_major, egl_minor, eglQueryString(renderer->egl_display,
                                                 EGL_VENDOR));
    printf("GLES renderer: %s\n",
           (const char *)glGetString(GL_RENDERER));
    printf("GLES version: %s\n",
           (const char *)glGetString(GL_VERSION));
    printf("EGL buffer age: %s\n",
           renderer->has_buffer_age ? "EGL_EXT_buffer_age" : "unavailable");
    printf("scanout: %s, frames: %s\n",
           renderer->scanout_format == GBM_FORMAT_XRGB2101010
               ? "XRGB2101010" : "XRGB8888",
           rgb10_frames ? "10-bit RGB" : "4:2:2");
    return 0;
}

static void renderer_destroy(struct renderer *renderer)
{
    if (renderer->max_bpc_raised) {
        if (idisplay_set_max_bpc(renderer->drm_fd,
                                 renderer->target->connector_id,
                                 renderer->previous_max_bpc) != 0) {
            fprintf(stderr, "could not restore max bpc %llu: %s\n",
                    (unsigned long long)renderer->previous_max_bpc,
                    strerror(errno));
        }
        renderer->max_bpc_raised = false;
    }

    if (renderer->egl_display != EGL_NO_DISPLAY &&
        renderer->egl_context != EGL_NO_CONTEXT) {
        (void)eglMakeCurrent(renderer->egl_display, renderer->egl_surface,
                             renderer->egl_surface, renderer->egl_context);

        if (renderer->texture_yuv422 != 0) {
            glDeleteTextures(1, &renderer->texture_yuv422);
        }
        if (renderer->texture_rgb10 != 0) {
            glDeleteTextures(1, &renderer->texture_rgb10);
        }
        if (renderer->program_rgb10 != 0) {
            glDeleteProgram(renderer->program_rgb10);
        }
        if (renderer->vertex_buffer != 0) {
            glDeleteBuffers(1, &renderer->vertex_buffer);
        }
        if (renderer->program_yuv422 != 0) {
            glDeleteProgram(renderer->program_yuv422);
        }
    }

    if (renderer->pending_bo != NULL && renderer->gbm_surface != NULL) {
        gbm_surface_release_buffer(renderer->gbm_surface,
                                   renderer->pending_bo);
        renderer->pending_bo = NULL;
    }

    if (renderer->current_bo != NULL && renderer->gbm_surface != NULL) {
        gbm_surface_release_buffer(renderer->gbm_surface,
                                   renderer->current_bo);
        renderer->current_bo = NULL;
    }

    if (renderer->egl_display != EGL_NO_DISPLAY) {
        (void)eglMakeCurrent(renderer->egl_display, EGL_NO_SURFACE,
                             EGL_NO_SURFACE, EGL_NO_CONTEXT);
        if (renderer->egl_surface != EGL_NO_SURFACE) {
            (void)eglDestroySurface(renderer->egl_display,
                                    renderer->egl_surface);
        }
        if (renderer->egl_context != EGL_NO_CONTEXT) {
            (void)eglDestroyContext(renderer->egl_display,
                                    renderer->egl_context);
        }
        (void)eglTerminate(renderer->egl_display);
    }

    if (renderer->gbm_surface != NULL) {
        gbm_surface_destroy(renderer->gbm_surface);
    }
    if (renderer->gbm_device != NULL) {
        gbm_device_destroy(renderer->gbm_device);
    }
}

/* When the panel last started scanning out a new frame. Only the display
 * thread reads or writes it. */
static struct {
    /* The kernel stamps page flips on CLOCK_MONOTONIC. */
    bool monotonic;
    /* The last flip: the kernel's stamp, or the time its event was read
     * when the stamp is unusable. */
    double last_flip;
    /* The kernel's stamp alone, 0 when unusable. Vblanks are counted on
     * from this one, so a guess would not do. */
    double last_vblank;
} flip_clock;

static void page_flip_handler(int fd, unsigned int frame,
                              unsigned int seconds, unsigned int useconds,
                              void *data)
{
    (void)fd;
    (void)frame;

    struct renderer *renderer = data;
    renderer->flip_pending = false;

    const double now = monotonic_seconds();
    const double stamp = (double)seconds + (double)useconds / 1000000.0;
    const bool usable = flip_clock.monotonic && stamp > 0.0 &&
                        stamp <= now + 0.001 && now - stamp < 5.0;
    flip_clock.last_flip = usable ? stamp : now;
    flip_clock.last_vblank = usable ? stamp : 0.0;
}

/* The flipped frame the sender has not been told about yet. */
struct frame_ack_link {
    int fd;
    bool broken;
    bool pending;
    uint64_t frame_id;
    double received_at;
};

/* Call once the pending flip has completed. */
static void frame_ack_send(struct frame_ack_link *link,
                           struct stream_metrics *metrics)
{
    if (!link->pending) {
        return;
    }
    link->pending = false;

    const double flipped = flip_clock.last_flip;
    timing_add(&metrics->present, (flipped - link->received_at) * 1000.0);
    if (link->broken) {
        return;
    }

    const struct ids_frame_ack ack = {
        .frame_id = link->frame_id,
        .present_us = span_microseconds(link->received_at, flipped),
        .ack_delay_us = span_microseconds(flipped, monotonic_seconds()),
    };
    uint8_t bytes[IDS_ACK_SIZE];
    ids_frame_ack_encode(bytes, &ack);
    const ssize_t sent = send(link->fd, bytes, sizeof(bytes),
                              MSG_DONTWAIT | MSG_NOSIGNAL);
    /* A full socket drops this record, and so does a sender that never
     * reads. Part of a record would leave the sender unable to find the
     * next one, so none follow it. */
    if (sent > 0 && (size_t)sent != sizeof(bytes)) {
        link->broken = true;
    }
}

static int renderer_complete_pending_flip(struct renderer *renderer,
                                          bool interruptible,
                                          double *wait_ms)
{
    if (!renderer->flip_pending) {
        *wait_ms = 0.0;
        return 0;
    }

    const double wait_start = monotonic_seconds();
    drmEventContext context = {
        .version = 2,
        .page_flip_handler = page_flip_handler,
    };

    while (renderer->flip_pending) {
        struct pollfd descriptor = {
            .fd = renderer->drm_fd,
            .events = POLLIN,
        };

        const int result = poll(&descriptor, 1, -1);
        if (result > 0) {
            if ((descriptor.revents & POLLIN) != 0) {
                if (drmHandleEvent(renderer->drm_fd, &context) != 0) {
                    return -1;
                }
            }
            continue;
        }
        if (result < 0 && errno == EINTR) {
            if (interruptible && stop_requested) {
                return -2;
            }
            continue;
        }
        return -1;
    }

    if (renderer->pending_bo == NULL) {
        fprintf(stderr, "page flip completed without a pending GBM buffer\n");
        return -1;
    }

    if (renderer->current_bo != NULL) {
        gbm_surface_release_buffer(renderer->gbm_surface,
                                   renderer->current_bo);
    }
    renderer->current_bo = renderer->pending_bo;
    renderer->pending_bo = NULL;

    *wait_ms = (monotonic_seconds() - wait_start) * 1000.0;
    return 0;
}

/*
 * Uploads one update and shows it. A NULL slot redraws the whole panel from
 * the textures as they are, for a brightness or Night Shift change while no
 * frames arrive; call it only after a first frame reached the panel.
 */
static int renderer_present(struct renderer *renderer,
                            const struct frame_slot *slot,
                            bool present_to_kms,
                            double *render_ms)
{
    const struct ids_frame_header *header = slot != NULL ? &slot->header : NULL;
    struct damage_set current_damage;
    damage_set_from_update(header != NULL ? header->rect_count : 0u,
                           slot != NULL ? slot->rects : NULL,
                           &current_damage);
    if (renderer->brightness_redraw_pending) {
        current_damage.full = true;
        current_damage.rect_count = 0u;
    }
    const double render_start = monotonic_seconds();

    /* One RGBA8 texel holds a 4:2:2 pixel pair or one 10-bit pixel. */
    const uint32_t fourcc =
        header != NULL ? header->fourcc : renderer->last_fourcc;
    const bool rgb10 = fourcc == FRAME_FOURCC_L10R;
    if (rgb10 && !renderer->rgb10_frames) {
        fprintf(stderr, "renderer was not built for 10-bit frames\n");
        return -1;
    }
    const uint32_t pixels_per_texel = rgb10 ? 1u : 2u;
    const size_t bytes_per_pixel = rgb10 ? 4u : 2u;

    glPixelStorei(GL_UNPACK_ALIGNMENT, 1);
    glActiveTexture(rgb10 ? GL_TEXTURE3 : GL_TEXTURE2);
    glBindTexture(GL_TEXTURE_2D,
                  rgb10 ? renderer->texture_rgb10 : renderer->texture_yuv422);

    if (header == NULL) {
        /* A redraw: the textures already hold the picture. */
    } else if (header->rect_count == 0u) {
        const uint8_t *plane_y = slot->plane_y;
        glTexSubImage2D(GL_TEXTURE_2D, 0, 0, 0,
                        (GLsizei)(IDISPLAY_WIDTH / pixels_per_texel),
                        (GLsizei)IDISPLAY_HEIGHT,
                        GL_RGBA, GL_UNSIGNED_BYTE, plane_y);
    } else {
        const uint8_t *plane_y = slot->plane_y;
        size_t payload_offset = 0u;
        for (uint32_t i = 0; i < header->rect_count; ++i) {
            const struct ids_rect *rect = &slot->rects[i];
            glTexSubImage2D(
                GL_TEXTURE_2D, 0,
                (GLint)(rect->x / pixels_per_texel),
                (GLint)rect->y,
                (GLsizei)(rect->width / pixels_per_texel),
                (GLsizei)rect->height,
                GL_RGBA, GL_UNSIGNED_BYTE,
                plane_y + payload_offset);
            payload_offset +=
                (size_t)rect->width *
                (size_t)rect->height * bytes_per_pixel;
        }
    }

    renderer->last_fourcc = fourcc;

    const GLfloat brightness =
        (GLfloat)brightness_software_scale(renderer->brightness_unit);
    const GLfloat tint_g = renderer->night ? NIGHT_TINT_G : 1.0f;
    const GLfloat tint_b = renderer->night ? NIGHT_TINT_B : 1.0f;
    if (rgb10) {
        glUseProgram(renderer->program_rgb10);
        glUniform1i(renderer->uniform_rgb10, 3);
        glUniform1f(renderer->uniform_brightness_rgb10, brightness);
        glUniform3f(renderer->uniform_tint_rgb10, NIGHT_TINT_R, tint_g, tint_b);
    } else {
        glUseProgram(renderer->program_yuv422);
        glUniform1i(renderer->uniform_yuv422, 2);
        glUniform1f(renderer->uniform_brightness_yuv422, brightness);
        glUniform3f(renderer->uniform_tint_yuv422, NIGHT_TINT_R, tint_g, tint_b);
    }

    glViewport(0, 0, (GLsizei)IDISPLAY_WIDTH,
               (GLsizei)IDISPLAY_HEIGHT);

    glBindBuffer(GL_ARRAY_BUFFER, renderer->vertex_buffer);
    glEnableVertexAttribArray(0);
    glEnableVertexAttribArray(1);
    glVertexAttribPointer(0, 2, GL_FLOAT, GL_FALSE,
                          4 * (GLsizei)sizeof(GLfloat),
                          (const void *)0);
    glVertexAttribPointer(1, 2, GL_FLOAT, GL_FALSE,
                          4 * (GLsizei)sizeof(GLfloat),
                          (const void *)(2 * sizeof(GLfloat)));

    EGLint buffer_age = 0;
    if (renderer->has_buffer_age) {
        if (!eglQuerySurface(renderer->egl_display, renderer->egl_surface,
                             EGL_BUFFER_AGE_EXT, &buffer_age)) {
            renderer->buffer_age_query_failures += 1u;
            buffer_age = 0;
        }
    }

    if (buffer_age > renderer->max_buffer_age) {
        renderer->max_buffer_age = buffer_age;
    }

    struct ids_rect redraw_rects[REDRAW_MAX_RECTS];
    size_t redraw_count = 0u;
    const bool partial_redraw =
        renderer->has_buffer_age &&
        build_partial_redraw_rects(
            &renderer->damage_history, &current_damage, buffer_age,
            redraw_rects, REDRAW_MAX_RECTS, &redraw_count);

    if (partial_redraw) {
        glEnable(GL_SCISSOR_TEST);
        for (size_t i = 0; i < redraw_count; ++i) {
            int x = 0;
            int y = 0;
            int width = 0;
            int height = 0;
            frame_rect_to_gl_scissor(
                &redraw_rects[i], &x, &y, &width, &height);
            glScissor((GLint)x, (GLint)y, (GLsizei)width, (GLsizei)height);
            glDrawArrays(GL_TRIANGLE_STRIP, 0, 4);
        }
        glDisable(GL_SCISSOR_TEST);
    } else {
        glDisable(GL_SCISSOR_TEST);
        glDrawArrays(GL_TRIANGLE_STRIP, 0, 4);
    }

    const GLenum gl_error = glGetError();
    if (gl_error != GL_NO_ERROR) {
        fprintf(stderr, "OpenGL render failed: 0x%04x\n", gl_error);
        return -1;
    }

    if (!eglSwapBuffers(renderer->egl_display, renderer->egl_surface)) {
        fprintf(stderr, "eglSwapBuffers failed: 0x%04x\n",
                (unsigned)eglGetError());
        return -1;
    }

    if (renderer->brightness_redraw_pending) {
        renderer->brightness_redraw_pending = false;
    }

    if (partial_redraw) {
        renderer->partial_redraw_frames += 1u;
        renderer->partial_redraw_rects += redraw_count;
    } else {
        renderer->full_redraw_frames += 1u;
        if (renderer->has_buffer_age && buffer_age == 0) {
            renderer->buffer_age_zero_frames += 1u;
        } else if (renderer->has_buffer_age &&
                   buffer_age > 0 &&
                   !current_damage.full) {
            renderer->buffer_age_history_fallbacks += 1u;
        }
    }
    damage_history_push(&renderer->damage_history, &current_damage);

    struct gbm_bo *next_bo =
        gbm_surface_lock_front_buffer(renderer->gbm_surface);
    if (next_bo == NULL) {
        fprintf(stderr, "gbm_surface_lock_front_buffer failed\n");
        return -1;
    }

    const double render_end = monotonic_seconds();
    *render_ms = (render_end - render_start) * 1000.0;

    if (!present_to_kms) {
        // The GL texture state now includes this delta, but the corresponding
        // scanout is obsolete. Releasing the swapped BO lets the next queued
        // frame catch up without losing stateful yuvf updates.
        gbm_surface_release_buffer(renderer->gbm_surface, next_bo);
        return 0;
    }

    struct drm_fb *framebuffer = framebuffer_for_bo(next_bo);
    if (framebuffer == NULL) {
        gbm_surface_release_buffer(renderer->gbm_surface, next_bo);
        return -1;
    }

    if (renderer->flip_pending || renderer->pending_bo != NULL) {
        fprintf(stderr, "renderer attempted to queue a second pending flip\n");
        gbm_surface_release_buffer(renderer->gbm_surface, next_bo);
        return -1;
    }

    if (!renderer->modeset_active) {
        /* A 10-bit buffer reaches the panel as 10 bits only when the link
         * may carry them; amdgpu caps "max bpc" at 8 by default. The kernel
         * still lowers the depth itself when the link lacks bandwidth. */
        if (renderer->scanout_format == GBM_FORMAT_XRGB2101010 &&
            !renderer->max_bpc_raised) {
            uint64_t previous = 0u;
            const int raised = idisplay_raise_max_bpc(
                renderer->drm_fd, renderer->target->connector_id, 10u,
                &previous);
            if (raised > 0) {
                renderer->max_bpc_raised = true;
                renderer->previous_max_bpc = previous;
                printf("connector max bpc: %llu -> 10\n",
                       (unsigned long long)previous);
            } else if (raised < 0) {
                fprintf(stderr, "could not raise max bpc to 10: %s\n",
                        strerror(errno));
            }
        }

        uint32_t connector_id = renderer->target->connector_id;
        drmModeModeInfo mode = renderer->target->mode;
        if (drmModeSetCrtc(renderer->drm_fd, renderer->target->crtc_id,
                           framebuffer->fb_id, 0, 0, &connector_id, 1,
                           &mode) != 0) {
            fprintf(stderr, "initial drmModeSetCrtc failed: %s\n",
                    strerror(errno));
            gbm_surface_release_buffer(renderer->gbm_surface, next_bo);
            return -1;
        }

        renderer->current_bo = next_bo;
        renderer->modeset_active = true;
        return 0;
    }

    renderer->pending_bo = next_bo;
    renderer->flip_pending = true;
    if (drmModePageFlip(renderer->drm_fd, renderer->target->crtc_id,
                        framebuffer->fb_id, DRM_MODE_PAGE_FLIP_EVENT,
                        renderer) != 0) {
        fprintf(stderr, "drmModePageFlip failed: %s\n", strerror(errno));
        renderer->flip_pending = false;
        renderer->pending_bo = NULL;
        gbm_surface_release_buffer(renderer->gbm_surface, next_bo);
        return -1;
    }

    return 0;
}

static void metrics_record(struct stream_metrics *metrics,
                           const struct ids_frame_header *header,
                           double wall_seconds,
                           double render_ms,
                           double flip_ms,
                           double total_ms)
{
    if (metrics->have_previous_frame_id) {
        if (header->frame_id <= metrics->previous_frame_id) {
            metrics->presentation_order_errors += 1u;
        } else if (header->frame_id > metrics->previous_frame_id + 1u) {
            metrics->presentation_skips +=
                header->frame_id - metrics->previous_frame_id - 1u;
        }
    } else {
        metrics->first_wall_seconds = wall_seconds;
        metrics->have_previous_frame_id = true;
    }

    metrics->previous_frame_id = header->frame_id;
    metrics->last_wall_seconds = wall_seconds;
    metrics->frames += 1u;

    timing_add(&metrics->render, render_ms);
    timing_add(&metrics->flip, flip_ms);
    timing_add(&metrics->total, total_ms);
}

static void print_metrics(const struct stream_metrics *metrics,
                          const struct frame_mailbox *mailbox,
                          const struct renderer *renderer)
{
    double source_seconds = 0.0;
    if (mailbox->received_frames > 1u &&
        mailbox->last_pts_nanos > mailbox->first_pts_nanos) {
        source_seconds =
            (double)(mailbox->last_pts_nanos - mailbox->first_pts_nanos) /
            1000000000.0;
    }

    double wall_seconds = 0.0;
    if (metrics->frames > 1u &&
        metrics->last_wall_seconds > metrics->first_wall_seconds) {
        wall_seconds =
            metrics->last_wall_seconds - metrics->first_wall_seconds;
    }

    const double source_fps =
        source_seconds > 0.0
            ? (double)(mailbox->received_frames - 1u) / source_seconds
            : 0.0;
    const double presented_fps =
        wall_seconds > 0.0
            ? (double)(metrics->frames - 1u) / wall_seconds
            : 0.0;

    printf("\niDisplay 5K stream viewer\n");
    printf("---------------------------\n");
    printf("received frames: %llu\n",
           (unsigned long long)mailbox->received_frames);
    printf("full updates: %llu\n",
           (unsigned long long)mailbox->received_full_frames);
    printf("delta updates: %llu rects=%llu\n",
           (unsigned long long)mailbox->received_delta_frames,
           (unsigned long long)mailbox->received_delta_rects);
    printf("transport sequence errors: %llu\n",
           (unsigned long long)mailbox->transport_sequence_errors);
    printf("source cadence: %.3f fps\n", source_fps);
    printf("presented frames: %llu\n",
           (unsigned long long)metrics->frames);
    printf("receiver max queued updates: %zu\n",
           mailbox->max_ready_count);
    printf("A/V sync catch-up drops: %llu\n",
           (unsigned long long)metrics->sync_drops);
    printf("late-latch: skipped=%llu waited=%llu\n",
           (unsigned long long)metrics->latch_skips,
           (unsigned long long)metrics->latch_waits);
    printf("last byte to panel: mean=%.3f ms max=%.3f ms\n",
           timing_mean(&metrics->present), metrics->present.max_ms);
    printf("presentation skipped frame IDs: %llu\n",
           (unsigned long long)metrics->presentation_skips);
    printf("presentation order errors: %llu\n",
           (unsigned long long)metrics->presentation_order_errors);
    printf("local present cadence: %.3f fps\n", presented_fps);
    printf("receiver: mean=%.3f ms max=%.3f ms\n",
           timing_mean(&mailbox->receive), mailbox->receive.max_ms);
    printf("receiver free-slot wait: mean=%.3f ms max=%.3f ms\n",
           timing_mean(&mailbox->free_slot_wait),
           mailbox->free_slot_wait.max_ms);
    printf("GPU upload+render: mean=%.3f ms max=%.3f ms\n",
           timing_mean(&metrics->render), metrics->render.max_ms);
    printf("Radeon redraws: full=%llu partial=%llu rects=%llu\n",
           (unsigned long long)renderer->full_redraw_frames,
           (unsigned long long)renderer->partial_redraw_frames,
           (unsigned long long)renderer->partial_redraw_rects);
    printf("EGL buffer age: supported=%s max=%d zero=%llu "
           "history_fallbacks=%llu query_failures=%llu\n",
           renderer->has_buffer_age ? "yes" : "no",
           renderer->max_buffer_age,
           (unsigned long long)renderer->buffer_age_zero_frames,
           (unsigned long long)renderer->buffer_age_history_fallbacks,
           (unsigned long long)renderer->buffer_age_query_failures);
    printf("A/V sync wait: mean=%.3f ms max=%.3f ms caps=%llu\n",
           timing_mean(&metrics->audio_sync_wait),
           metrics->audio_sync_wait.max_ms,
           (unsigned long long)metrics->audio_sync_wait_caps);
    printf("KMS flip wait: mean=%.3f ms max=%.3f ms\n",
           timing_mean(&metrics->flip), metrics->flip.max_ms);
    printf("display-thread work: mean=%.3f ms max=%.3f ms\n",
           timing_mean(&metrics->total), metrics->total.max_ms);
}

#define SELF_TEST_CHECK(condition)                                        \
    do {                                                                  \
        if (!(condition)) {                                               \
            fprintf(stderr, "self-test failed at line %d: %s\n",          \
                    __LINE__, #condition);                                \
            return 1;                                                     \
        }                                                                 \
    } while (0)

/*
 * Hardware-free checks. The rules in imac5k-core.h first, then the receiver
 * thread against a socket pair: a cursor record, then a stop record.
 */
static int self_test(void)
{
    if (idisplay_core_self_test() != 0) {
        return 1;
    }

    uint8_t raw[FRAME_HEADER_SIZE];
    int sockets[2];
    struct frame_mailbox mailbox;
    SELF_TEST_CHECK(socketpair(AF_UNIX, SOCK_STREAM, 0, sockets) == 0);
    SELF_TEST_CHECK(frame_mailbox_init(&mailbox, sockets[0]) == 0);
    /* A flipped frame is reported on the sender's end of the socket, with
     * the 20 ms between its last byte and the flip. */
    struct stream_metrics metrics = {0};
    struct frame_ack_link ack_link = {
        .fd = sockets[0], .pending = true, .frame_id = 7u, .received_at = 1.0,
    };
    flip_clock.last_flip = 1.02;
    frame_ack_send(&ack_link, &metrics);
    uint8_t ack_bytes[IDS_ACK_SIZE];
    struct ids_frame_ack ack = {0};
    SELF_TEST_CHECK(read(sockets[1], ack_bytes, sizeof(ack_bytes)) ==
                    (ssize_t)sizeof(ack_bytes));
    SELF_TEST_CHECK(ids_frame_ack_decode(ack_bytes, &ack) == IDS_RECORD_OK);
    SELF_TEST_CHECK(ack.frame_id == 7u && ack.present_us >= 19999u &&
                    ack.present_us <= 20001u && ack.ack_delay_us > 0u);
    SELF_TEST_CHECK(!ack_link.pending && metrics.present.count == 1u);
    frame_ack_send(&ack_link, &metrics);
    SELF_TEST_CHECK(metrics.present.count == 1u);
    SELF_TEST_CHECK(!frame_mailbox_wait_ready_until(
        &mailbox, monotonic_seconds() + 0.005));
    uint32_t ready_bytes = 0u;
    SELF_TEST_CHECK(!frame_mailbox_next_ready_bytes(&mailbox, &ready_bytes));

    const struct ids_cursor_record cursor = {.x = 320u, .y = 240u, .visible = 1u};
    ids_cursor_record_encode(raw, &cursor);
    SELF_TEST_CHECK(write(sockets[1], raw, sizeof(raw)) == (ssize_t)sizeof(raw));

    ids_stop_record_encode(raw, IDS_STOP_STOPPED);
    SELF_TEST_CHECK(write(sockets[1], raw, sizeof(raw)) == (ssize_t)sizeof(raw));
    receiver_thread_main(&mailbox);
    SELF_TEST_CHECK(mailbox.closed && !mailbox.failed && mailbox.ready_count == 0);
    SELF_TEST_CHECK(mailbox.cursor_visible && mailbox.cursor_x == 320u && mailbox.cursor_y == 240u);
    SELF_TEST_CHECK(mailbox.stop_message && strcmp(mailbox.stop_message, "Streaming stopped") == 0);
    frame_mailbox_destroy(&mailbox);
    close(sockets[0]);
    close(sockets[1]);

    /* A 10-bit delta is accepted; a 4:2:2 delta after it ends the session,
     * since it cannot build on 10-bit frames. */
    SELF_TEST_CHECK(socketpair(AF_UNIX, SOCK_STREAM, 0, sockets) == 0);
    SELF_TEST_CHECK(frame_mailbox_init(&mailbox, sockets[0]) == 0);
    struct ids_frame_header header = {
        .width = IDISPLAY_WIDTH,
        .height = IDISPLAY_HEIGHT,
        .fourcc = FRAME_FOURCC_L10R,
        .plane_count = 1u,
        .stride_y = FRAME_RGB10_STRIDE,
        .size_y = 3u * 2u * 4u,
        .rect_count = 1u,
    };
    const struct ids_rect rect = {.x = 1u, .y = 1u, .width = 3u, .height = 2u};
    uint8_t rect_bytes[FRAME_RECT_DESCRIPTOR_SIZE];
    uint8_t pixels[3u * 2u * 4u] = {0};
    ids_rect_encode(rect_bytes, &rect);
    ids_frame_header_encode(raw, &header);
    SELF_TEST_CHECK(write(sockets[1], raw, sizeof(raw)) == (ssize_t)sizeof(raw));
    SELF_TEST_CHECK(write(sockets[1], rect_bytes, sizeof(rect_bytes)) ==
                    (ssize_t)sizeof(rect_bytes));
    SELF_TEST_CHECK(write(sockets[1], pixels, sizeof(pixels)) ==
                    (ssize_t)sizeof(pixels));
    header.frame_id = 1u;
    header.fourcc = FRAME_FOURCC_YUVF;
    header.stride_y = FRAME_YUV422_STRIDE;
    header.size_y = 4u * 2u * 2u;
    ids_frame_header_encode(raw, &header);
    SELF_TEST_CHECK(write(sockets[1], raw, sizeof(raw)) == (ssize_t)sizeof(raw));
    puts("self-test: the next rejection is expected");
    receiver_thread_main(&mailbox);
    SELF_TEST_CHECK(mailbox.closed && mailbox.failed);
    SELF_TEST_CHECK(mailbox.ready_count == 1u);
    SELF_TEST_CHECK(mailbox.session_fourcc == FRAME_FOURCC_L10R);
    frame_mailbox_destroy(&mailbox);
    close(sockets[0]);
    close(sockets[1]);

    /* Night Shift bytes share the brightness pipe without moving the
     * brightness, and only a change asks for a redraw. */
    int night_pipe[2];
    SELF_TEST_CHECK(pipe(night_pipe) == 0);
    struct renderer panel = {0};
    SELF_TEST_CHECK(renderer_configure_brightness(&panel, night_pipe[0]) == 0);
    const uint8_t night_on[] = {40u, IDS_WORKER_NIGHT_ON};
    SELF_TEST_CHECK(write(night_pipe[1], night_on, sizeof(night_on)) ==
                    (ssize_t)sizeof(night_on));
    SELF_TEST_CHECK(renderer_drain_brightness(&panel) == 0);
    SELF_TEST_CHECK(panel.night && panel.brightness_unit == 40u &&
                    panel.brightness_redraw_pending);
    panel.brightness_redraw_pending = false;
    const uint8_t night_again = IDS_WORKER_NIGHT_ON;
    SELF_TEST_CHECK(write(night_pipe[1], &night_again, 1u) == 1);
    SELF_TEST_CHECK(renderer_drain_brightness(&panel) == 0);
    SELF_TEST_CHECK(panel.night && !panel.brightness_redraw_pending);
    const uint8_t night_off = IDS_WORKER_NIGHT_OFF;
    SELF_TEST_CHECK(write(night_pipe[1], &night_off, 1u) == 1);
    SELF_TEST_CHECK(renderer_drain_brightness(&panel) == 0);
    SELF_TEST_CHECK(!panel.night && panel.brightness_redraw_pending &&
                    panel.brightness_unit == 40u);
    close(night_pipe[0]);
    close(night_pipe[1]);

    /* With nothing to show, the display loop gets control back after one
     * wait, so it can apply that change to a still picture. */
    SELF_TEST_CHECK(socketpair(AF_UNIX, SOCK_STREAM, 0, sockets) == 0);
    SELF_TEST_CHECK(frame_mailbox_init(&mailbox, sockets[0]) == 0);
    bool idle = false;
    SELF_TEST_CHECK(frame_mailbox_acquire_next(&mailbox, &idle) == NULL);
    SELF_TEST_CHECK(idle);
    frame_mailbox_destroy(&mailbox);
    close(sockets[0]);
    close(sockets[1]);

    puts("imac5k-stream self-test passed");
    return 0;
}

static void usage(const char *program)
{
    printf("usage: %s [--device /dev/dri/cardN] [--bind TARGET] "
           "[--brightness-fd FD] [--self-test]\n",
           program);
    puts("");
    puts("receives iDisplay 5120x2880 updates, packed 4:2:2 (yuvf) or");
    puts("10-bit RGB (l10r), and converts them with Radeon GLES before");
    puts("stitched-panel page flips (XRGB2101010 for 10-bit sessions)");
    printf("default bind: %s\n", DEFAULT_BIND);
    puts("--self-test validates transport and damage history without DRM access");
}

/*
 * The worker builds its renderer for 4:2:2 before a sender connects. A 10-bit
 * session rebuilds it once, before the first page flip, keeping the
 * brightness pipe and the last brightness it read.
 */
static int renderer_rebuild(struct renderer *renderer, int drm_fd,
                            const struct idisplay_scanout_target *target,
                            bool rgb10_frames, bool deep_scanout)
{
    const int brightness_fd = renderer->brightness_fd;
    const uint8_t brightness_unit = renderer->brightness_unit;
    const bool night = renderer->night;
    renderer_destroy(renderer);
    const int result =
        renderer_init(renderer, drm_fd, target, rgb10_frames, deep_scanout);
    renderer->brightness_fd = brightness_fd;
    renderer->brightness_unit = brightness_unit;
    renderer->night = night;
    renderer->brightness_redraw_pending = false;
    return result;
}

int main(int argc, char **argv)
{
    const char *device = "/dev/dri/card0";
    const char *bind_address = DEFAULT_BIND;
    int brightness_fd = -1;
    bool run_self_test = false;

    for (int i = 1; i < argc; ++i) {
        if (strcmp(argv[i], "--device") == 0) {
            if (++i >= argc) {
                fprintf(stderr, "--device requires a path\n");
                return 64;
            }
            device = argv[i];
        } else if (strcmp(argv[i], "--bind") == 0) {
            if (++i >= argc) {
                fputs("--bind requires HOST:PORT or [IPv6%scope]:PORT\n", stderr);
                return 64;
            }
            bind_address = argv[i];
        } else if (strcmp(argv[i], "--brightness-fd") == 0) {
            if (++i >= argc) {
                fputs("--brightness-fd requires a file descriptor\n", stderr);
                return 64;
            }
            char *end = NULL;
            errno = 0;
            const long parsed = strtol(argv[i], &end, 10);
            if (errno != 0 || end == argv[i] || *end != '\0' ||
                parsed < 0 || parsed > INT32_MAX) {
                fprintf(stderr,
                        "invalid --brightness-fd value: %s\n",
                        argv[i]);
                return 64;
            }
            brightness_fd = (int)parsed;
        } else if (strcmp(argv[i], "--self-test") == 0) {
            run_self_test = true;
        } else if (strcmp(argv[i], "--help") == 0 ||
                   strcmp(argv[i], "-h") == 0) {
            usage(argv[0]);
            return 0;
        } else {
            fprintf(stderr, "unknown argument: %s\n", argv[i]);
            usage(argv[0]);
            return 64;
        }
    }

    if (run_self_test) {
        return self_test() || idisplay_audio_self_test();
    }

    struct sigaction action = {
        .sa_handler = handle_signal,
    };
    sigemptyset(&action.sa_mask);
    if (sigaction(SIGINT, &action, NULL) != 0 ||
        sigaction(SIGTERM, &action, NULL) != 0) {
        perror("sigaction");
        return 1;
    }

    int result = 1;
    int drm_fd = -1;
    int listener_fd = -1;
    int client_fd = -1;
    struct frame_mailbox frame_mailbox = {0};
    bool frame_mailbox_initialized = false;
    pthread_t receiver_thread;
    bool receiver_started = false;
    struct renderer renderer = {0};
    struct idisplay_overlay cursor = {0};
    struct idisplay_overlay startup = {0};
    struct idisplay_scanout_target target = {0};
    struct stream_metrics metrics = {0};
    struct idisplay_audio_sink *audio_sink = NULL;
    struct frame_ack_link ack_link = {.fd = -1};
    struct present_cost present_cost = PRESENT_COST_INITIAL;
    double refresh_period = 0.0;
    bool late_latch = false;

    drm_fd = open(device, O_RDWR | O_CLOEXEC);
    if (drm_fd < 0) {
        fprintf(stderr, "failed to open %s: %s\n", device, strerror(errno));
        goto cleanup;
    }

    if (drmIsMaster(drm_fd) != 1) {
        fprintf(stderr,
                "stream viewer requires DRM master; run from a text console "
                "with the compositor/display manager stopped\n");
        goto cleanup;
    }

    if (idisplay_find_scanout_target(drm_fd, &target) != 0) {
        fprintf(stderr,
                "no connected 5120x2880 stitched mode found on %s\n", device);
        goto cleanup;
    }

    printf("target: connector=%u crtc=%u mode=%ux%u@%d\n",
           target.connector_id, target.crtc_id, target.mode.hdisplay,
           target.mode.vdisplay, target.mode.vrefresh);

    /* latch_decide counts vblanks on from the kernel's flip stamps, so it
     * needs them on this process's clock. IDISPLAY_LATE_LATCH=0 turns it
     * off and flips every frame as it is picked up. */
    uint64_t monotonic_stamps = 0u;
    flip_clock.monotonic =
        drmGetCap(drm_fd, DRM_CAP_TIMESTAMP_MONOTONIC,
                  &monotonic_stamps) == 0 && monotonic_stamps == 1u;
    refresh_period = refresh_period_seconds(
        target.mode.clock, target.mode.htotal, target.mode.vtotal,
        target.mode.vrefresh);
    const char *latch_setting = getenv("IDISPLAY_LATE_LATCH");
    late_latch = flip_clock.monotonic && refresh_period > 0.0 &&
                 !(latch_setting != NULL && strcmp(latch_setting, "0") == 0);
    printf("present timing: refresh=%.3f ms flip stamps=%s late-latch=%s\n",
           refresh_period * 1000.0,
           flip_clock.monotonic ? "monotonic" : "unusable",
           late_latch ? "on" : "off");

    if (disable_target_crtc(drm_fd, &target) != 0) {
        fprintf(stderr, "failed to power down idle panel CRTC %u: %s\n",
                target.crtc_id, strerror(errno));
        goto cleanup;
    }
    puts("idle panel scanout disabled; waiting for source");

    if (renderer_init(&renderer, drm_fd, &target, false, false) != 0) {
        goto cleanup;
    }
    if (renderer_configure_brightness(&renderer, brightness_fd) != 0) {
        goto cleanup;
    }

    if (idisplay_audio_sink_create(&audio_sink) != 0) {
        fprintf(stderr,
                "failed to start speaker audio sink: %s\n",
                strerror(errno));
        goto cleanup;
    }

    listener_fd = create_listener(bind_address);
    if (listener_fd < 0) {
        goto cleanup;
    }

    printf("listening on %s for 5120x2880 yuvf/l10r frames\n", bind_address);
    fflush(stdout);

    client_fd = accept4(listener_fd, NULL, NULL, SOCK_CLOEXEC);
    if (client_fd < 0) {
        if (errno == EINTR && stop_requested) {
            result = 0;
            goto cleanup;
        }
        perror("accept4");
        goto cleanup;
    }

    /* Frame acks are 32 bytes each and time-critical: Nagle would hold one
     * back until the sender acknowledged the one before, and the sender
     * would count that wait as display latency. */
    const int no_delay = 1;
    if (setsockopt(client_fd, IPPROTO_TCP, TCP_NODELAY,
                   &no_delay, sizeof(no_delay)) != 0) {
        fprintf(stderr, "warning: setsockopt(TCP_NODELAY) failed: %s\n",
                strerror(errno));
    }

    /* Identify a capable receiver before allocating the 5K mailbox and modesetting. */
    if (send(client_fd, IDS_CAP_MAGIC, 8, MSG_NOSIGNAL) != 8) goto cleanup;

    int receive_buffer_bytes = 0;
    socklen_t receive_buffer_length = sizeof(receive_buffer_bytes);
    if (getsockopt(client_fd, SOL_SOCKET, SO_RCVBUF,
                   &receive_buffer_bytes, &receive_buffer_length) == 0) {
        printf("transport socket: SO_RCVBUF=%d bytes\n",
               receive_buffer_bytes);
    } else {
        fprintf(stderr, "warning: getsockopt(SO_RCVBUF) failed: %s\n",
                strerror(errno));
    }

    puts("transport connected; starting dedicated receiver thread");
    fflush(stdout);

    if (frame_mailbox_init(&frame_mailbox, client_fd) != 0) {
        fprintf(stderr, "failed to allocate/init ordered frame mailbox\n");
        goto cleanup;
    }
    frame_mailbox_initialized = true;
    frame_mailbox.cursor = &cursor;
    frame_mailbox.crtc_id = target.crtc_id;
    ack_link.fd = client_fd;
    /* The cursor byte, then the layouts this worker shows besides 4:2:2.
     * One write, so a sender that waits briefly for the second part gets
     * both together. Older senders read the cursor byte only. */
    uint8_t greeting[1u + IDS_FORMATS_MESSAGE_SIZE];
    greeting[0] = '0';
    if (idisplay_overlay_present(&startup, drm_fd, &target, NULL)
        && idisplay_cursor_init(&cursor, drm_fd, target.crtc_id)) greeting[0] = '1';
    memcpy(greeting + 1, IDS_FORMATS_MAGIC, 8);
    greeting[1u + 8u] = IDS_FORMAT_L10R;
    if (send(client_fd, greeting, sizeof(greeting), MSG_NOSIGNAL)
        != (ssize_t)sizeof(greeting)) goto cleanup;


    const int thread_result =
        pthread_create(&receiver_thread, NULL, receiver_thread_main,
                       &frame_mailbox);
    if (thread_result != 0) {
        fprintf(stderr, "pthread_create(receiver) failed: %s\n",
                strerror(thread_result));
        goto cleanup;
    }
    receiver_started = true;

    while (!stop_requested) {
        /* Nothing follows the frame being flipped: report it once it is on
         * the panel, not whenever the next frame happens to arrive. */
        if (renderer.flip_pending &&
            !frame_mailbox_wait_ready_until(
                &frame_mailbox,
                monotonic_seconds() +
                    (refresh_period > 0.0 ? refresh_period : 0.017) +
                    0.003)) {
            double idle_flip_ms = 0.0;
            const int idle_flip_result =
                renderer_complete_pending_flip(&renderer, true,
                                               &idle_flip_ms);
            if (idle_flip_result == -2 && stop_requested) {
                result = 0;
                break;
            }
            if (idle_flip_result != 0) {
                break;
            }
            frame_ack_send(&ack_link, &metrics);
        }

        bool idle = false;
        struct frame_slot *slot =
            frame_mailbox_acquire_next(&frame_mailbox, &idle);
        if (slot == NULL && idle) {
            /* Nothing new to show: apply a brightness or Night Shift change
             * to the picture already on the panel. */
            if (renderer_drain_brightness(&renderer) != 0) {
                break;
            }
            if (renderer.brightness_redraw_pending && renderer.modeset_active) {
                double idle_flip_ms = 0.0;
                const int idle_flip =
                    renderer_complete_pending_flip(&renderer, true, &idle_flip_ms);
                if (idle_flip == -2 && stop_requested) {
                    result = 0;
                    break;
                }
                frame_ack_send(&ack_link, &metrics);
                double idle_render_ms = 0.0;
                if (idle_flip != 0 ||
                    renderer_present(&renderer, NULL, true, &idle_render_ms) != 0) {
                    break;
                }
            }
            continue;
        }
        if (slot == NULL) {
            pthread_mutex_lock(&frame_mailbox.mutex);
            const bool closed = frame_mailbox.closed;
            const bool failed = frame_mailbox.failed;
            pthread_mutex_unlock(&frame_mailbox.mutex);

            if (stop_requested) {
                result = 0;
            } else if (closed) {
                if (failed) {
                    fprintf(stderr, "receiver thread terminated with an error\n");
                } else {
                    puts("transport closed by sender");
                    result = metrics.frames > 0u ? 0 : 1;
                }
            }
            break;
        }

        /* The first 10-bit frame, before anything reached the panel. */
        if (!renderer.modeset_active && !renderer.rgb10_frames &&
            slot->header.fourcc == FRAME_FOURCC_L10R) {
            if (renderer_rebuild(&renderer, drm_fd, &target, true, true) != 0) {
                fprintf(stderr, "failed to build the 10-bit renderer\n");
                break;
            }
        }

        const double frame_start = monotonic_seconds();
        double audio_sync_wait_ms = 0.0;
        bool audio_sync_wait_cap = false;
        const double audio_sync_ms =
            wait_for_audio_timeline(
                audio_sink,
                slot->header.pts_nanos,
                &audio_sync_wait_ms,
                &audio_sync_wait_cap);
        timing_add(
            &metrics.audio_sync_wait,
            audio_sync_wait_ms);
        if (audio_sync_wait_cap) {
            metrics.audio_sync_wait_caps += 1u;
        }

        /*
         * Delta updates are stateful, so every received update must be applied
         * in order. If the display side falls behind, the bounded receiver FIFO
         * backpressures TCP; the source mailbox then coalesces later SCK damage
         * into the newest pending update.
         */
        double flip_ms = 0.0;
        const int flip_result =
            renderer_complete_pending_flip(&renderer, true, &flip_ms);
        if (flip_result == -2 && stop_requested) {
            result = 0;
            break;
        }
        if (flip_result != 0) {
            break;
        }
        frame_ack_send(&ack_link, &metrics);

        if (renderer_drain_brightness(&renderer) != 0) {
            break;
        }

        /* A 10-bit session never drops the frame that sets the mode: if
         * the kernel refuses the 10-bit buffer, that full frame is shown
         * again on an 8-bit one. */
        const bool drop_late_frame =
            !(renderer.rgb10_frames && !renderer.modeset_active) &&
            audio_sync_ms < -VIDEO_AUDIO_DROP_LATE_MS &&
            frame_mailbox_has_ready(&frame_mailbox);

        /* Whether this frame is flipped or only applied: latch_decide in
         * imac5k-core.h. The frame that sets the mode is always shown. A
         * wait ends when a frame arrives or its time is up, so two rounds
         * decide; the bound covers a wait that returns early. */
        bool superseded = false;
        bool waited = false;
        for (int round = 0;
             round < 4 && late_latch && renderer.modeset_active &&
             !drop_late_frame && !stop_requested;
             ++round) {
            const double now = monotonic_seconds();
            uint32_t newer_bytes = slot->header.size_y;
            const bool newer_ready =
                frame_mailbox_next_ready_bytes(&frame_mailbox, &newer_bytes);
            const bool every_refresh =
                slot->arrival_gap > refresh_period * 0.5 &&
                slot->arrival_gap < refresh_period * 1.5;
            const struct latch_input latch = {
                .now = now,
                .next_vblank = next_vblank_after(
                    now, flip_clock.last_vblank, refresh_period),
                .received_at = slot->received_at,
                .source_interval = every_refresh ? refresh_period : 0.0,
                .newer_ready = newer_ready,
                .cost_in_hand_ms = present_cost_estimate_ms(
                    &present_cost, slot->header.size_y),
                .cost_newer_ms = present_cost_estimate_ms(
                    &present_cost, newer_bytes),
            };
            const struct latch_decision decision = latch_decide(&latch);
            if (decision.action != LATCH_WAIT) {
                superseded = decision.action == LATCH_SKIP;
                break;
            }
            waited = true;
            (void)frame_mailbox_wait_ready_until(
                &frame_mailbox, decision.wait_until);
        }
        if (waited) {
            metrics.latch_waits += 1u;
        }
        const bool skip_scanout = drop_late_frame || superseded;

        double render_ms = 0.0;
        int present_result =
            renderer_present(
                &renderer,
                slot,
                !skip_scanout,
                &render_ms);
        if (present_result != 0 && renderer.rgb10_frames &&
            renderer.scanout_format == GBM_FORMAT_XRGB2101010 &&
            !renderer.modeset_active && slot->header.rect_count == 0u) {
            fputs("10-bit scanout refused; showing 10-bit frames on an "
                  "8-bit scanout\n", stderr);
            if (renderer_rebuild(&renderer, drm_fd, &target, true, false) != 0) {
                break;
            }
            present_result =
                renderer_present(&renderer, slot, true, &render_ms);
        }
        if (present_result != 0) {
            break;
        }
        present_cost_observe(&present_cost, slot->header.size_y, render_ms);

        if (skip_scanout) {
            if (drop_late_frame) {
                metrics.sync_drops += 1u;
            } else {
                metrics.latch_skips += 1u;
            }
            frame_mailbox_release_display(&frame_mailbox, slot);
            continue;
        }

        /* The first frame sets the mode without a flip, so it has no
         * flip stamp to report. */
        if (renderer.flip_pending) {
            ack_link.pending = true;
            ack_link.frame_id = slot->header.frame_id;
            ack_link.received_at = slot->received_at;
        }

        const double frame_end = monotonic_seconds();
        const double total_ms =
            (frame_end - frame_start) * 1000.0;

        if (audio_sync_wait_ms > 4.0 ||
            render_ms > 25.0 ||
            flip_ms > 25.0 ||
            total_ms > 33.0) {
            fprintf(stderr,
                    "slow display: frame=%llu sync_wait=%.3f ms "
                    "render=%.3f ms flip=%.3f ms total=%.3f ms%s\n",
                    (unsigned long long)slot->header.frame_id,
                    audio_sync_wait_ms,
                    render_ms,
                    flip_ms,
                    total_ms,
                    audio_sync_wait_cap ? " sync-cap" : "");
        }

        metrics_record(
            &metrics, &slot->header, frame_end,
            render_ms, flip_ms, total_ms);

        if (metrics.frames == 1u) {
            idisplay_overlay_destroy(&startup);
            pthread_mutex_lock(&frame_mailbox.mutex);
            frame_mailbox.cursor_ready = true;
            present_cursor(&frame_mailbox);
            pthread_mutex_unlock(&frame_mailbox.mutex);
            printf("first frame visible: id=%llu pts=%llu\n",
                   (unsigned long long)slot->header.frame_id,
                   (unsigned long long)slot->header.pts_nanos);
        } else if ((metrics.frames % 60u) == 0u) {
            pthread_mutex_lock(&frame_mailbox.mutex);
            const uint64_t received_frames = frame_mailbox.received_frames;
            const size_t queued_updates = frame_mailbox.ready_count;
            const struct timing_stat receive_stat = frame_mailbox.receive;
            pthread_mutex_unlock(&frame_mailbox.mutex);

            printf("visible frames=%llu received=%llu queued=%zu "
                   "recv=%.2fms sync_wait=%.2fms render=%.2fms "
                   "flip=%.2fms total=%.2fms to_panel=%.2fms "
                   "latch_skips=%llu "
                   "av_delta=%+.2fms audio_buffer_error=%+.2fms\n",
                   (unsigned long long)metrics.frames,
                   (unsigned long long)received_frames,
                   queued_updates,
                   timing_mean(&receive_stat),
                   timing_mean(&metrics.audio_sync_wait),
                   timing_mean(&metrics.render),
                   timing_mean(&metrics.flip),
                   timing_mean(&metrics.total),
                   timing_mean(&metrics.present),
                   (unsigned long long)metrics.latch_skips,
                   audio_sync_ms,
                   idisplay_audio_sink_buffer_error_ms(audio_sink));
        }
        fflush(stdout);
        frame_mailbox_release_display(&frame_mailbox, slot);
    }

cleanup:
    if (receiver_started) {
        shutdown(client_fd, SHUT_RDWR);
        if (frame_mailbox_initialized) {
            frame_mailbox_close(&frame_mailbox, false);
        }
        (void)pthread_join(receiver_thread, NULL);
        receiver_started = false;
    }

    if (renderer.flip_pending) {
        double final_flip_ms = 0.0;
        const int finish_result =
            renderer_complete_pending_flip(&renderer, false, &final_flip_ms);
        if (finish_result != 0) {
            fprintf(stderr, "failed to complete final KMS page flip\n");
            result = 1;
        }
    }

    idisplay_overlay_destroy(&startup);
    idisplay_cursor_hide(&cursor, target.crtc_id);
    idisplay_overlay_destroy(&cursor);
    if (!stop_requested && frame_mailbox_initialized) {
        const char *message = frame_mailbox.stop_message ? frame_mailbox.stop_message : stop_message(0);
        printf("receiver session ended: %s\n", message);
        idisplay_show_stop_message(drm_fd, &target, message, &stop_requested);
    }

    if (drm_fd >= 0 && target.crtc_id != 0) {
        if (disable_target_crtc(drm_fd, &target) != 0) {
            fprintf(stderr, "failed to disable panel CRTC during cleanup: %s\n",
                    strerror(errno));
            result = 1;
        } else if (renderer.modeset_active) {
            puts("panel scanout disabled after source session");
        }
    }

    if (metrics.frames > 0u && frame_mailbox_initialized) {
        print_metrics(&metrics, &frame_mailbox, &renderer);
    }

    if (client_fd >= 0) {
        close(client_fd);
    }
    if (listener_fd >= 0) {
        close(listener_fd);
    }
    if (frame_mailbox_initialized) {
        frame_mailbox_destroy(&frame_mailbox);
    }
    idisplay_audio_sink_destroy(audio_sink);
    renderer_destroy(&renderer);
    if (drm_fd >= 0) {
        close(drm_fd);
    }

    return result;
}
