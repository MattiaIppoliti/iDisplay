#define _POSIX_C_SOURCE 200809L

#include "imac5k-receiver.h"

#include <errno.h>
#include <pthread.h>
#include <stdlib.h>
#include <sys/socket.h>
#include <sys/types.h>
#include <time.h>

enum frame_slot_state {
    FRAME_SLOT_FREE = 0,
    FRAME_SLOT_RECEIVING,
    FRAME_SLOT_READY,
    FRAME_SLOT_DISPLAY,
};

struct frame_mailbox {
    pthread_mutex_t mutex;
    pthread_cond_t ready;
    pthread_cond_t free_slot;
    struct frame_slot slots[FRAME_MAILBOX_SLOTS];
    enum frame_slot_state states[FRAME_MAILBOX_SLOTS];
    int ready_queue[FRAME_MAILBOX_SLOTS];
    size_t ready_head;
    size_t ready_tail;
    struct frame_mailbox_stats stats;
    uint64_t previous_received_id;
    bool have_previous_received_id;
    double last_received_at;
    int client_fd;
    const volatile sig_atomic_t *stop_requested;
    struct frame_cursor_sink cursor;
    bool cursor_ready;
    bool cursor_visible;
    uint32_t cursor_x;
    uint32_t cursor_y;
};

double monotonic_seconds(void)
{
    struct timespec now;
    if (clock_gettime(CLOCK_MONOTONIC, &now) != 0) {
        return 0.0;
    }

    return (double)now.tv_sec + (double)now.tv_nsec / 1000000000.0;
}

/* The clock the timed waits count on. On Linux the condition variables
 * follow the monotonic clock, so a step of the wall clock (NTP at boot)
 * cannot stretch a 100 ms wait. macOS has no pthread_condattr_setclock, so
 * the host test stays on the wall clock. */
#if defined(__linux__)
#define WAIT_CLOCK CLOCK_MONOTONIC
#else
#define WAIT_CLOCK CLOCK_REALTIME
#endif

static int wait_condition_init(pthread_cond_t *condition)
{
    pthread_condattr_t attributes;
    int result = pthread_condattr_init(&attributes);
    if (result != 0) {
        return result;
    }
#if defined(__linux__)
    result = pthread_condattr_setclock(&attributes, WAIT_CLOCK);
#endif
    if (result == 0) {
        result = pthread_cond_init(condition, &attributes);
    }
    pthread_condattr_destroy(&attributes);
    return result;
}

static bool deadline_after(struct timespec *deadline, long long nanos)
{
    if (clock_gettime(WAIT_CLOCK, deadline) != 0) {
        return false;
    }
    deadline->tv_sec += (time_t)(nanos / 1000000000LL);
    deadline->tv_nsec += (long)(nanos % 1000000000LL);
    if (deadline->tv_nsec >= 1000000000L) {
        deadline->tv_sec += 1;
        deadline->tv_nsec -= 1000000000L;
    }
    return true;
}

static bool stopping(const struct frame_mailbox *mailbox)
{
    return *mailbox->stop_requested != 0;
}

/* 1 for `length` bytes, 0 for a hang-up before the first of them, -3 for a
 * signal that asked the worker to stop, another negative for a hang-up
 * halfway or a socket error. */
static int receive_exact(const struct frame_mailbox *mailbox,
                         void *buffer, size_t length)
{
    uint8_t *bytes = buffer;
    size_t offset = 0;

    while (offset < length) {
        const ssize_t received = recv(mailbox->client_fd, bytes + offset,
                                      length - offset, 0);
        if (received > 0) {
            offset += (size_t)received;
            continue;
        }
        if (received == 0) {
            return offset == 0 ? 0 : -2;
        }
        if (errno == EINTR && stopping(mailbox)) {
            return -3;
        }
        if (errno == EINTR) {
            continue;
        }
        return -1;
    }

    return 1;
}

struct frame_mailbox *frame_mailbox_create(
    int client_fd,
    const volatile sig_atomic_t *stop_requested,
    const struct frame_cursor_sink *cursor)
{
    struct frame_mailbox *mailbox = calloc(1, sizeof(*mailbox));
    if (mailbox == NULL) {
        return NULL;
    }
    mailbox->client_fd = client_fd;
    mailbox->stop_requested = stop_requested;
    if (cursor != NULL) {
        mailbox->cursor = *cursor;
    }

    if (pthread_mutex_init(&mailbox->mutex, NULL) != 0) {
        free(mailbox);
        return NULL;
    }
    if (wait_condition_init(&mailbox->ready) != 0) {
        pthread_mutex_destroy(&mailbox->mutex);
        free(mailbox);
        return NULL;
    }
    if (wait_condition_init(&mailbox->free_slot) != 0) {
        pthread_cond_destroy(&mailbox->ready);
        pthread_mutex_destroy(&mailbox->mutex);
        free(mailbox);
        return NULL;
    }

    for (size_t i = 0; i < FRAME_MAILBOX_SLOTS; ++i) {
        /* Room for a full 10-bit frame. A 4:2:2 session only touches the
         * first half, so its pages stay untouched. */
        mailbox->slots[i].plane_y = malloc(FRAME_MAX_BYTES);
        if (mailbox->slots[i].plane_y == NULL) {
            frame_mailbox_destroy(mailbox);
            return NULL;
        }
    }

    return mailbox;
}

void frame_mailbox_destroy(struct frame_mailbox *mailbox)
{
    if (mailbox == NULL) {
        return;
    }
    for (size_t i = 0; i < FRAME_MAILBOX_SLOTS; ++i) {
        free(mailbox->slots[i].plane_y);
    }
    pthread_cond_destroy(&mailbox->free_slot);
    pthread_cond_destroy(&mailbox->ready);
    pthread_mutex_destroy(&mailbox->mutex);
    free(mailbox);
}

void frame_mailbox_close(struct frame_mailbox *mailbox, bool failed)
{
    pthread_mutex_lock(&mailbox->mutex);
    mailbox->stats.closed = true;
    mailbox->stats.failed = mailbox->stats.failed || failed;
    pthread_cond_broadcast(&mailbox->ready);
    pthread_cond_broadcast(&mailbox->free_slot);
    pthread_mutex_unlock(&mailbox->mutex);
}

static size_t slot_index(const struct frame_mailbox *mailbox,
                         const struct frame_slot *slot)
{
    return (size_t)(slot - mailbox->slots);
}

/* A free slot to read the next record into, once the display loop has let
 * one go. NULL when the session is over; *closed says whether somebody
 * closed the mailbox. */
static struct frame_slot *begin_receive(struct frame_mailbox *mailbox,
                                        bool *closed)
{
    const double wait_start = monotonic_seconds();
    pthread_mutex_lock(&mailbox->mutex);

    struct frame_slot *slot = NULL;
    while (slot == NULL && !mailbox->stats.closed && !stopping(mailbox)) {
        for (size_t i = 0; i < FRAME_MAILBOX_SLOTS; ++i) {
            if (mailbox->states[i] == FRAME_SLOT_FREE) {
                slot = &mailbox->slots[i];
                mailbox->states[i] = FRAME_SLOT_RECEIVING;
                break;
            }
        }

        if (slot == NULL) {
            struct timespec deadline;
            if (!deadline_after(&deadline, 100000000LL)) {
                break;
            }
            (void)pthread_cond_timedwait(
                &mailbox->free_slot, &mailbox->mutex, &deadline);
        }
    }

    timing_add(&mailbox->stats.free_slot_wait,
               (monotonic_seconds() - wait_start) * 1000.0);
    *closed = mailbox->stats.closed;
    pthread_mutex_unlock(&mailbox->mutex);
    return slot;
}

static void cancel_receive(struct frame_mailbox *mailbox,
                           struct frame_slot *slot)
{
    pthread_mutex_lock(&mailbox->mutex);
    const size_t index = slot_index(mailbox, slot);
    if (mailbox->states[index] == FRAME_SLOT_RECEIVING) {
        mailbox->states[index] = FRAME_SLOT_FREE;
        pthread_cond_signal(&mailbox->free_slot);
    }
    pthread_mutex_unlock(&mailbox->mutex);
}

/* Ends the receiver thread's session: gives the slot back and closes. */
static void *end_session(struct frame_mailbox *mailbox,
                         struct frame_slot *slot, bool failed)
{
    cancel_receive(mailbox, slot);
    frame_mailbox_close(mailbox, failed);
    return NULL;
}

static int publish(struct frame_mailbox *mailbox, struct frame_slot *slot,
                   double receive_ms)
{
    pthread_mutex_lock(&mailbox->mutex);

    struct frame_mailbox_stats *stats = &mailbox->stats;
    const size_t index = slot_index(mailbox, slot);
    if (mailbox->states[index] != FRAME_SLOT_RECEIVING) {
        pthread_mutex_unlock(&mailbox->mutex);
        return -1;
    }

    if (mailbox->have_previous_received_id) {
        if (slot->header.frame_id != mailbox->previous_received_id + 1u) {
            stats->transport_sequence_errors += 1u;
        }
    } else {
        if (slot->header.frame_id != 0u) {
            stats->transport_sequence_errors += 1u;
        }
        stats->first_pts_nanos = slot->header.pts_nanos;
        mailbox->have_previous_received_id = true;
    }

    mailbox->previous_received_id = slot->header.frame_id;
    stats->last_pts_nanos = slot->header.pts_nanos;
    stats->received_frames += 1u;
    if (slot->header.rect_count == 0u) {
        stats->received_full_frames += 1u;
    } else {
        stats->received_delta_frames += 1u;
        stats->received_delta_rects += slot->header.rect_count;
    }
    timing_add(&stats->receive, receive_ms);
    slot->receive_ms = receive_ms;
    slot->received_at = monotonic_seconds();
    slot->arrival_gap = mailbox->last_received_at > 0.0
        ? slot->received_at - mailbox->last_received_at
        : 0.0;
    mailbox->last_received_at = slot->received_at;

    if (stats->ready_count >= FRAME_MAILBOX_SLOTS) {
        pthread_mutex_unlock(&mailbox->mutex);
        return -1;
    }

    mailbox->states[index] = FRAME_SLOT_READY;
    mailbox->ready_queue[mailbox->ready_tail] = (int)index;
    mailbox->ready_tail =
        (mailbox->ready_tail + 1u) % FRAME_MAILBOX_SLOTS;
    stats->ready_count += 1u;
    if (stats->ready_count > stats->max_ready_count) {
        stats->max_ready_count = stats->ready_count;
    }

    pthread_cond_signal(&mailbox->ready);
    pthread_mutex_unlock(&mailbox->mutex);
    return 0;
}

struct frame_slot *frame_mailbox_acquire_next(struct frame_mailbox *mailbox,
                                              bool *idle)
{
    pthread_mutex_lock(&mailbox->mutex);

    while (mailbox->stats.ready_count == 0u &&
           !mailbox->stats.closed && !stopping(mailbox)) {
        if (idle != NULL && *idle) {
            break;
        }
        struct timespec deadline;
        if (!deadline_after(&deadline, 100000000LL)) {
            pthread_mutex_unlock(&mailbox->mutex);
            return NULL;
        }

        if (pthread_cond_timedwait(&mailbox->ready, &mailbox->mutex,
                                   &deadline) == ETIMEDOUT &&
            idle != NULL) {
            *idle = true;
        }
    }

    struct frame_slot *slot = NULL;
    if (mailbox->stats.ready_count > 0u) {
        if (idle != NULL) {
            *idle = false;
        }
        const size_t index = (size_t)mailbox->ready_queue[mailbox->ready_head];
        mailbox->ready_head =
            (mailbox->ready_head + 1u) % FRAME_MAILBOX_SLOTS;
        mailbox->stats.ready_count -= 1u;
        slot = &mailbox->slots[index];
        mailbox->states[index] = FRAME_SLOT_DISPLAY;
    }

    pthread_mutex_unlock(&mailbox->mutex);
    return slot;
}

void frame_mailbox_release_display(struct frame_mailbox *mailbox,
                                   struct frame_slot *slot)
{
    if (slot == NULL) {
        return;
    }
    pthread_mutex_lock(&mailbox->mutex);
    const size_t index = slot_index(mailbox, slot);
    if (mailbox->states[index] == FRAME_SLOT_DISPLAY) {
        mailbox->states[index] = FRAME_SLOT_FREE;
        pthread_cond_signal(&mailbox->free_slot);
    }
    pthread_mutex_unlock(&mailbox->mutex);
}

bool frame_mailbox_has_ready(struct frame_mailbox *mailbox)
{
    pthread_mutex_lock(&mailbox->mutex);
    const bool has_ready = mailbox->stats.ready_count > 0u;
    pthread_mutex_unlock(&mailbox->mutex);
    return has_ready;
}

bool frame_mailbox_wait_ready_until(struct frame_mailbox *mailbox,
                                    double until)
{
    pthread_mutex_lock(&mailbox->mutex);
    while (mailbox->stats.ready_count == 0u &&
           !mailbox->stats.closed && !stopping(mailbox)) {
        const double remaining = until - monotonic_seconds();
        struct timespec deadline;
        if (remaining <= 0.0 ||
            !deadline_after(&deadline,
                            (long long)(remaining * 1000000000.0))) {
            break;
        }
        (void)pthread_cond_timedwait(&mailbox->ready, &mailbox->mutex,
                                     &deadline);
    }
    const bool ready = mailbox->stats.ready_count > 0u;
    pthread_mutex_unlock(&mailbox->mutex);
    return ready;
}

bool frame_mailbox_next_ready_bytes(struct frame_mailbox *mailbox,
                                    uint32_t *bytes)
{
    pthread_mutex_lock(&mailbox->mutex);
    const bool ready = mailbox->stats.ready_count > 0u;
    if (ready) {
        const int index = mailbox->ready_queue[mailbox->ready_head];
        *bytes = mailbox->slots[(size_t)index].header.size_y;
    }
    pthread_mutex_unlock(&mailbox->mutex);
    return ready;
}

void frame_mailbox_stats(struct frame_mailbox *mailbox,
                         struct frame_mailbox_stats *stats)
{
    pthread_mutex_lock(&mailbox->mutex);
    *stats = mailbox->stats;
    pthread_mutex_unlock(&mailbox->mutex);
}

/* The caller holds the mutex. */
static void present_cursor(struct frame_mailbox *mailbox)
{
    if (mailbox->cursor.move != NULL) {
        mailbox->cursor.move(mailbox->cursor.context, mailbox->cursor_visible,
                             mailbox->cursor_x, mailbox->cursor_y);
    }
}

void frame_mailbox_cursor_ready(struct frame_mailbox *mailbox)
{
    pthread_mutex_lock(&mailbox->mutex);
    mailbox->cursor_ready = true;
    present_cursor(mailbox);
    pthread_mutex_unlock(&mailbox->mutex);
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
    if (mailbox->cursor_ready) {
        present_cursor(mailbox);
    }
    pthread_mutex_unlock(&mailbox->mutex);
}

/* Deltas build on the frames before them, so a session cannot switch
 * layout halfway. */
static bool accept_format(struct frame_mailbox *mailbox, uint32_t fourcc)
{
    pthread_mutex_lock(&mailbox->mutex);
    const uint32_t session_fourcc = mailbox->stats.session_fourcc;
    if (session_fourcc == 0u) {
        mailbox->stats.session_fourcc = fourcc;
    }
    pthread_mutex_unlock(&mailbox->mutex);

    if (session_fourcc == 0u) {
        printf("session pixel format: %s\n", frame_format_name(fourcc));
        fflush(stdout);
        return true;
    }
    if (fourcc != session_fourcc) {
        fprintf(stderr, "frame format changed mid-session: %s to %s\n",
                frame_format_name(session_fourcc),
                frame_format_name(fourcc));
        return false;
    }
    return true;
}

static void report_slow_receive(const struct ids_frame_header *header,
                                double receive_ms)
{
    const uint64_t payload_bytes =
        (uint64_t)header->size_y +
        (uint64_t)header->rect_count * FRAME_RECT_DESCRIPTOR_SIZE;
    const double receive_gbps =
        receive_ms > 0.0
            ? (double)payload_bytes * 8.0 / receive_ms / 1000000.0
            : 0.0;
    fprintf(stderr,
            "slow receive pipeline: frame=%llu type=%s rects=%u "
            "bytes=%.2fMiB receive=%.3fms rate=%.2fGb/s\n",
            (unsigned long long)header->frame_id,
            header->rect_count == 0u ? "FULL" : "DELTA",
            header->rect_count,
            (double)payload_bytes / (1024.0 * 1024.0),
            receive_ms,
            receive_gbps);
}

void *frame_mailbox_receive(void *data)
{
    struct frame_mailbox *mailbox = data;

    while (!stopping(mailbox)) {
        bool closed = false;
        struct frame_slot *slot = begin_receive(mailbox, &closed);
        if (slot == NULL) {
            if (stopping(mailbox) || closed) {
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
            receive_exact(mailbox, raw_header, sizeof(raw_header));
        if (header_result == 0 ||
            (header_result == -3 && stopping(mailbox))) {
            return end_session(mailbox, slot, false);
        }
        if (header_result != 1) {
            fprintf(stderr, "failed to receive complete frame header\n");
            return end_session(mailbox, slot, true);
        }

        uint8_t stop_reason;
        struct ids_cursor_record cursor;
        if (ids_stop_record_decode(raw_header, &stop_reason) == IDS_RECORD_OK) {
            pthread_mutex_lock(&mailbox->mutex);
            mailbox->stats.stop_reason = stop_reason;
            pthread_mutex_unlock(&mailbox->mutex);
            return end_session(mailbox, slot, false);
        }
        if (ids_cursor_record_decode(raw_header, &cursor) == IDS_RECORD_OK) {
            receive_cursor(mailbox, &cursor);
            cancel_receive(mailbox, slot);
            continue;
        }

        if (parse_frame_header(raw_header, &slot->header) != 0 ||
            !accept_format(mailbox, slot->header.fourcc)) {
            return end_session(mailbox, slot, true);
        }

        const double receive_start = monotonic_seconds();

        if (slot->header.rect_count > 0u) {
            uint8_t raw_rects[
                FRAME_MAX_RECTS * FRAME_RECT_DESCRIPTOR_SIZE
            ];
            const size_t rect_bytes =
                (size_t)slot->header.rect_count *
                FRAME_RECT_DESCRIPTOR_SIZE;
            if (receive_exact(mailbox, raw_rects, rect_bytes) != 1 ||
                parse_frame_rects(raw_rects, &slot->header,
                                  slot->rects) != 0) {
                if (!stopping(mailbox)) {
                    fprintf(stderr,
                            "failed to receive/parse delta descriptors\n");
                }
                return end_session(mailbox, slot, !stopping(mailbox));
            }
        }

        if (receive_exact(mailbox, slot->plane_y,
                          slot->header.size_y) != 1) {
            if (!stopping(mailbox)) {
                fprintf(stderr, "failed to receive complete frame payload\n");
            }
            return end_session(mailbox, slot, !stopping(mailbox));
        }
        const double receive_ms =
            (monotonic_seconds() - receive_start) * 1000.0;

        if (receive_ms > 16.667) {
            report_slow_receive(&slot->header, receive_ms);
        }

        if (publish(mailbox, slot, receive_ms) != 0) {
            fprintf(stderr, "failed to publish received frame\n");
            return end_session(mailbox, slot, true);
        }
    }

    frame_mailbox_close(mailbox, false);
    return NULL;
}
