/* imac5k-receiver.h: the video session's receiving half.
 *
 * One thread reads the sender's records off the socket and sorts them: a
 * frame goes into a three-slot mailbox in arrival order, a cursor record
 * goes to the cursor sink, a stop record ends the session with its reason.
 * The display loop takes frames out at its own pace. A full mailbox stops
 * the reads, which backpressures TCP.
 *
 * pthread and sockets only: no DRM, no GL. `make host-test` runs the checks
 * in imac5k-receiver-test.c on any machine with a C compiler, and the
 * worker's --self-test runs them on the iMac. */

#ifndef IDISPLAY_IMAC5K_RECEIVER_H
#define IDISPLAY_IMAC5K_RECEIVER_H

#include <signal.h>

#include "imac5k-core.h"

#define FRAME_MAILBOX_SLOTS 3u

struct timing_stat {
    uint64_t count;
    double sum_ms;
    double max_ms;
};

static inline void timing_add(struct timing_stat *stat, double milliseconds)
{
    stat->count += 1;
    stat->sum_ms += milliseconds;
    if (milliseconds > stat->max_ms) {
        stat->max_ms = milliseconds;
    }
}

static inline double timing_mean(const struct timing_stat *stat)
{
    return stat->count == 0 ? 0.0 : stat->sum_ms / (double)stat->count;
}

/* CLOCK_MONOTONIC in seconds: the clock of `received_at` and of
 * frame_mailbox_wait_ready_until. */
double monotonic_seconds(void);

/* One received update. Read-only for the display loop, and its own until
 * frame_mailbox_release_display. */
struct frame_slot {
    struct ids_frame_header header;
    struct ids_rect rects[FRAME_MAX_RECTS];
    uint8_t *plane_y;
    double receive_ms;
    /* When the last payload byte was read, and how long after the frame
     * before it; 0 for the first frame. Monotonic seconds. */
    double received_at;
    double arrival_gap;
};

/* Where the pointer goes. `move` runs with the mailbox locked, on the
 * receiver thread or inside frame_mailbox_cursor_ready, never both at once.
 * `visible` is already false for a position outside the panel. */
struct frame_cursor_sink {
    void *context;
    void (*move)(void *context, bool visible, uint32_t x, uint32_t y);
};

struct frame_mailbox_stats {
    uint64_t received_frames;
    uint64_t received_full_frames;
    uint64_t received_delta_frames;
    uint64_t received_delta_rects;
    uint64_t transport_sequence_errors;
    uint64_t first_pts_nanos;
    uint64_t last_pts_nanos;
    size_t ready_count;
    size_t max_ready_count;
    struct timing_stat receive;
    struct timing_stat free_slot_wait;
    /* The first frame's fourcc, 0 before it. */
    uint32_t session_fourcc;
    /* IDS_STOP_* from the sender's stop record. 0 when the session ended
     * without one, which stop_message reads as a lost connection. */
    uint8_t stop_reason;
    bool closed;
    bool failed;
};

struct frame_mailbox;

/* `stop_requested` is the process's signal flag. Once it is set, a wait
 * returns within 100 ms and a read that the signal interrupted returns at
 * once; a read on another thread goes on until the caller shuts the socket
 * down. `cursor` may be NULL. NULL when memory runs out: the slots hold
 * three full 10-bit frames. */
struct frame_mailbox *frame_mailbox_create(
    int client_fd,
    const volatile sig_atomic_t *stop_requested,
    const struct frame_cursor_sink *cursor);
void frame_mailbox_destroy(struct frame_mailbox *mailbox);

/* The receiver thread's body, with pthread_create's signature. Returns once
 * the session is over: stop record, closed socket, bad record or signal.
 * The mailbox is closed by then. */
void *frame_mailbox_receive(void *mailbox);

/* Ends the session from the display side and wakes every waiter. The
 * caller shuts the socket down to interrupt a read in progress. */
void frame_mailbox_close(struct frame_mailbox *mailbox, bool failed);

/* The next update to show. With `idle` set, returns NULL and sets *idle
 * after one 100 ms wait without an update, so the caller can act on panel
 * changes while the picture stands still. */
struct frame_slot *frame_mailbox_acquire_next(struct frame_mailbox *mailbox,
                                              bool *idle);
void frame_mailbox_release_display(struct frame_mailbox *mailbox,
                                   struct frame_slot *slot);

bool frame_mailbox_has_ready(struct frame_mailbox *mailbox);
/* Waits for a ready frame until the monotonic time `until`. */
bool frame_mailbox_wait_ready_until(struct frame_mailbox *mailbox,
                                    double until);
/* The payload size of the frame next in line. False when none is ready. */
bool frame_mailbox_next_ready_bytes(struct frame_mailbox *mailbox,
                                    uint32_t *bytes);

/* The first frame is on the panel. Cursor records received so far were
 * kept back; the sink gets the latest one now and every later one as it
 * arrives. */
void frame_mailbox_cursor_ready(struct frame_mailbox *mailbox);

void frame_mailbox_stats(struct frame_mailbox *mailbox,
                         struct frame_mailbox_stats *stats);

int idisplay_receiver_self_test(void);

#endif
