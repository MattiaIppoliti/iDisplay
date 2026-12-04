/* Checks of imac5k-receiver.h over a socket pair. Like the core checks they
 * run in two places: inside the worker's --self-test on the iMac, and as
 * `make host-test` on any machine with a C compiler. Rejection cases print
 * the diagnostics the live path would. */

#define _POSIX_C_SOURCE 200809L

#include <pthread.h>
#include <sys/socket.h>
#include <time.h>
#include <unistd.h>

#include "imac5k-receiver.h"

#define RECEIVER_CHECK(condition)                                         \
    do {                                                                  \
        if (!(condition)) {                                               \
            fprintf(stderr, "self-test failed at %s:%d: %s\n",            \
                    __FILE__, __LINE__, #condition);                      \
            return 1;                                                     \
        }                                                                 \
    } while (0)

#define DELTA_WIDTH 4u
#define DELTA_HEIGHT 2u

static volatile sig_atomic_t never_stopped = 0;

struct cursor_log {
    unsigned moves;
    bool visible;
    uint32_t x;
    uint32_t y;
};

static void log_cursor(void *context, bool visible, uint32_t x, uint32_t y)
{
    struct cursor_log *log = context;
    log->moves += 1u;
    log->visible = visible;
    log->x = x;
    log->y = y;
}

struct session {
    int sender;
    int worker;
    struct frame_mailbox *mailbox;
};

static int session_open(struct session *session,
                        const volatile sig_atomic_t *stop_requested,
                        const struct frame_cursor_sink *cursor)
{
    int sockets[2];
    if (socketpair(AF_UNIX, SOCK_STREAM, 0, sockets) != 0) {
        return -1;
    }
    session->worker = sockets[0];
    session->sender = sockets[1];
    session->mailbox =
        frame_mailbox_create(session->worker, stop_requested, cursor);
    return session->mailbox == NULL ? -1 : 0;
}

/* The sender goes away between two records. */
static void session_hang_up(struct session *session)
{
    if (session->sender >= 0) {
        close(session->sender);
        session->sender = -1;
    }
}

static void session_close(struct session *session)
{
    session_hang_up(session);
    frame_mailbox_destroy(session->mailbox);
    close(session->worker);
}

static bool send_bytes(const struct session *session,
                       const void *bytes, size_t length)
{
    return write(session->sender, bytes, length) == (ssize_t)length;
}

/* A delta of one 4x2 rect whose payload is `fill` in every byte. */
static bool send_delta(const struct session *session, uint64_t frame_id,
                       uint32_t fourcc, uint8_t fill)
{
    const uint32_t bytes_per_pixel = frame_bytes_per_pixel(fourcc);
    const struct ids_frame_header header = {
        .frame_id = frame_id,
        .pts_nanos = 1000u + frame_id * 16u,
        .width = IDISPLAY_WIDTH,
        .height = IDISPLAY_HEIGHT,
        .fourcc = fourcc,
        .plane_count = 1u,
        .stride_y = IDISPLAY_WIDTH * bytes_per_pixel,
        .size_y = DELTA_WIDTH * DELTA_HEIGHT * bytes_per_pixel,
        .rect_count = 1u,
    };
    const struct ids_rect rect = {
        .x = 2u, .y = 6u, .width = DELTA_WIDTH, .height = DELTA_HEIGHT,
    };
    uint8_t raw_header[FRAME_HEADER_SIZE];
    uint8_t raw_rect[FRAME_RECT_DESCRIPTOR_SIZE];
    uint8_t pixels[DELTA_WIDTH * DELTA_HEIGHT * 4u];

    ids_frame_header_encode(raw_header, &header);
    ids_rect_encode(raw_rect, &rect);
    memset(pixels, fill, sizeof(pixels));
    return send_bytes(session, raw_header, sizeof(raw_header)) &&
           send_bytes(session, raw_rect, sizeof(raw_rect)) &&
           send_bytes(session, pixels, header.size_y);
}

static bool send_cursor(const struct session *session,
                        uint32_t x, uint32_t y, bool visible)
{
    const struct ids_cursor_record cursor = {
        .x = x, .y = y, .visible = visible ? 1u : 0u,
    };
    uint8_t raw[FRAME_HEADER_SIZE];
    ids_cursor_record_encode(raw, &cursor);
    return send_bytes(session, raw, sizeof(raw));
}

static bool send_stop(const struct session *session, uint8_t reason)
{
    uint8_t raw[FRAME_HEADER_SIZE];
    ids_stop_record_encode(raw, reason);
    return send_bytes(session, raw, sizeof(raw));
}

static struct frame_mailbox_stats stats_of(const struct session *session)
{
    struct frame_mailbox_stats stats;
    frame_mailbox_stats(session->mailbox, &stats);
    return stats;
}

/* Cursor records that arrive before the first frame is on the panel are
 * kept back, and the stop record's reason outlives the session. */
static int test_cursor_and_stop(void)
{
    struct cursor_log log = {0};
    const struct frame_cursor_sink sink = {.context = &log, .move = log_cursor};
    struct session session;
    RECEIVER_CHECK(session_open(&session, &never_stopped, &sink) == 0);

    RECEIVER_CHECK(send_cursor(&session, 100u, 50u, true));
    RECEIVER_CHECK(send_cursor(&session, 320u, 240u, true));
    RECEIVER_CHECK(send_stop(&session, IDS_STOP_STOPPED));
    session_hang_up(&session);
    frame_mailbox_receive(session.mailbox);

    struct frame_mailbox_stats stats = stats_of(&session);
    RECEIVER_CHECK(stats.closed && !stats.failed && stats.ready_count == 0u);
    RECEIVER_CHECK(stats.stop_reason == IDS_STOP_STOPPED);
    RECEIVER_CHECK(strcmp(stop_message(stats.stop_reason),
                          "Streaming stopped") == 0);
    RECEIVER_CHECK(log.moves == 0u);

    frame_mailbox_cursor_ready(session.mailbox);
    RECEIVER_CHECK(log.moves == 1u && log.visible &&
                   log.x == 320u && log.y == 240u);
    session_close(&session);

    /* Once the panel shows a frame, every record reaches the sink as it
     * arrives. A position outside the panel hides the pointer. */
    memset(&log, 0, sizeof(log));
    RECEIVER_CHECK(session_open(&session, &never_stopped, &sink) == 0);
    frame_mailbox_cursor_ready(session.mailbox);
    RECEIVER_CHECK(log.moves == 1u && !log.visible);
    RECEIVER_CHECK(send_cursor(&session, 7u, 9u, true));
    RECEIVER_CHECK(send_cursor(&session, IDISPLAY_WIDTH, 9u, true));
    session_hang_up(&session);
    frame_mailbox_receive(session.mailbox);
    RECEIVER_CHECK(log.moves == 3u && !log.visible &&
                   log.x == IDISPLAY_WIDTH && log.y == 9u);

    /* The sender left without a stop record. */
    stats = stats_of(&session);
    RECEIVER_CHECK(stats.closed && !stats.failed && stats.stop_reason == 0u);
    RECEIVER_CHECK(strcmp(stop_message(stats.stop_reason),
                          "Connection lost") == 0);
    session_close(&session);

    /* A session without a pointer plane has no sink. */
    RECEIVER_CHECK(session_open(&session, &never_stopped, NULL) == 0);
    RECEIVER_CHECK(send_cursor(&session, 7u, 9u, true));
    session_hang_up(&session);
    frame_mailbox_cursor_ready(session.mailbox);
    frame_mailbox_receive(session.mailbox);
    RECEIVER_CHECK(stats_of(&session).closed);
    session_close(&session);
    return 0;
}

/* A 10-bit delta is accepted; a 4:2:2 delta after it ends the session,
 * since it cannot build on 10-bit frames. */
static int test_format_is_fixed_by_the_first_frame(void)
{
    struct session session;
    RECEIVER_CHECK(session_open(&session, &never_stopped, NULL) == 0);
    RECEIVER_CHECK(stats_of(&session).session_fourcc == 0u);
    RECEIVER_CHECK(send_delta(&session, 0u, FRAME_FOURCC_L10R, 0x5au));
    RECEIVER_CHECK(send_delta(&session, 1u, FRAME_FOURCC_YUVF, 0x11u));
    session_hang_up(&session);
    puts("self-test: the next rejection is expected");
    fflush(stdout);
    frame_mailbox_receive(session.mailbox);

    const struct frame_mailbox_stats stats = stats_of(&session);
    RECEIVER_CHECK(stats.closed && stats.failed);
    RECEIVER_CHECK(stats.ready_count == 1u && stats.received_frames == 1u);
    RECEIVER_CHECK(stats.session_fourcc == FRAME_FOURCC_L10R);

    /* The frame that did arrive is still there to show. */
    uint32_t ready_bytes = 0u;
    RECEIVER_CHECK(frame_mailbox_has_ready(session.mailbox));
    RECEIVER_CHECK(frame_mailbox_next_ready_bytes(session.mailbox,
                                                  &ready_bytes));
    RECEIVER_CHECK(ready_bytes == DELTA_WIDTH * DELTA_HEIGHT * 4u);
    struct frame_slot *slot = frame_mailbox_acquire_next(session.mailbox, NULL);
    RECEIVER_CHECK(slot != NULL);
    RECEIVER_CHECK(slot->header.fourcc == FRAME_FOURCC_L10R &&
                   slot->header.rect_count == 1u &&
                   slot->header.size_y == ready_bytes);
    RECEIVER_CHECK(slot->rects[0].x == 2u && slot->rects[0].y == 6u &&
                   slot->rects[0].width == DELTA_WIDTH &&
                   slot->rects[0].height == DELTA_HEIGHT);
    RECEIVER_CHECK(slot->plane_y[0] == 0x5au &&
                   slot->plane_y[ready_bytes - 1u] == 0x5au);
    RECEIVER_CHECK(slot->received_at > 0.0 && slot->arrival_gap == 0.0);
    frame_mailbox_release_display(session.mailbox, slot);
    RECEIVER_CHECK(frame_mailbox_acquire_next(session.mailbox, NULL) == NULL);
    session_close(&session);
    return 0;
}

/* More frames than slots, with the receiver on its own thread as in the
 * worker: every frame comes out once, in the order it was sent. */
static int test_frames_come_out_in_arrival_order(void)
{
    enum { FRAMES = 2 * FRAME_MAILBOX_SLOTS + 1 };
    struct session session;
    RECEIVER_CHECK(session_open(&session, &never_stopped, NULL) == 0);
    for (uint64_t id = 0; id < FRAMES; ++id) {
        RECEIVER_CHECK(send_delta(&session, id, FRAME_FOURCC_YUVF,
                                  (uint8_t)(0x40u + id)));
    }
    session_hang_up(&session);

    pthread_t receiver;
    RECEIVER_CHECK(pthread_create(&receiver, NULL, frame_mailbox_receive,
                                  session.mailbox) == 0);
    for (uint64_t id = 0; id < FRAMES; ++id) {
        struct frame_slot *slot =
            frame_mailbox_acquire_next(session.mailbox, NULL);
        RECEIVER_CHECK(slot != NULL);
        RECEIVER_CHECK(slot->header.frame_id == id);
        RECEIVER_CHECK(slot->plane_y[0] == (uint8_t)(0x40u + id));
        frame_mailbox_release_display(session.mailbox, slot);
    }
    RECEIVER_CHECK(frame_mailbox_acquire_next(session.mailbox, NULL) == NULL);
    RECEIVER_CHECK(pthread_join(receiver, NULL) == 0);

    const struct frame_mailbox_stats stats = stats_of(&session);
    RECEIVER_CHECK(stats.closed && !stats.failed);
    RECEIVER_CHECK(stats.received_frames == FRAMES &&
                   stats.received_delta_frames == FRAMES &&
                   stats.received_delta_rects == FRAMES &&
                   stats.received_full_frames == 0u);
    RECEIVER_CHECK(stats.transport_sequence_errors == 0u);
    RECEIVER_CHECK(stats.max_ready_count >= 1u &&
                   stats.max_ready_count <= FRAME_MAILBOX_SLOTS);
    RECEIVER_CHECK(stats.first_pts_nanos == 1000u &&
                   stats.last_pts_nanos == 1000u + (FRAMES - 1u) * 16u);
    RECEIVER_CHECK(stats.receive.count == FRAMES);
    session_close(&session);
    return 0;
}

static int test_a_skipped_frame_id_is_counted(void)
{
    struct session session;
    RECEIVER_CHECK(session_open(&session, &never_stopped, NULL) == 0);
    RECEIVER_CHECK(send_delta(&session, 0u, FRAME_FOURCC_YUVF, 0u));
    RECEIVER_CHECK(send_delta(&session, 5u, FRAME_FOURCC_YUVF, 0u));
    session_hang_up(&session);
    frame_mailbox_receive(session.mailbox);

    const struct frame_mailbox_stats stats = stats_of(&session);
    RECEIVER_CHECK(stats.closed && !stats.failed);
    RECEIVER_CHECK(stats.received_frames == 2u && stats.ready_count == 2u);
    RECEIVER_CHECK(stats.transport_sequence_errors == 1u);
    session_close(&session);
    return 0;
}

/* A hang-up between records is the sender leaving. One inside a record is
 * a broken transport. */
static int test_a_record_cut_short_fails_the_session(void)
{
    struct session session;
    uint8_t raw[FRAME_HEADER_SIZE] = {0};
    RECEIVER_CHECK(session_open(&session, &never_stopped, NULL) == 0);
    RECEIVER_CHECK(send_bytes(&session, raw, 10u));
    session_hang_up(&session);
    puts("self-test: the next two rejections are expected");
    fflush(stdout);
    frame_mailbox_receive(session.mailbox);
    RECEIVER_CHECK(stats_of(&session).closed && stats_of(&session).failed);
    session_close(&session);

    /* A whole record that is none of the three kinds. */
    RECEIVER_CHECK(session_open(&session, &never_stopped, NULL) == 0);
    RECEIVER_CHECK(send_bytes(&session, raw, sizeof(raw)));
    session_hang_up(&session);
    frame_mailbox_receive(session.mailbox);
    RECEIVER_CHECK(stats_of(&session).closed && stats_of(&session).failed);
    RECEIVER_CHECK(stats_of(&session).received_frames == 0u);
    session_close(&session);
    return 0;
}

/* With nothing to show, the display loop gets control back after one wait,
 * so it can apply a brightness change to a still picture. */
static int test_an_idle_mailbox_hands_control_back(void)
{
    struct session session;
    RECEIVER_CHECK(session_open(&session, &never_stopped, NULL) == 0);

    uint32_t ready_bytes = 0u;
    RECEIVER_CHECK(!frame_mailbox_has_ready(session.mailbox));
    RECEIVER_CHECK(!frame_mailbox_next_ready_bytes(session.mailbox,
                                                   &ready_bytes));
    RECEIVER_CHECK(!frame_mailbox_wait_ready_until(
        session.mailbox, monotonic_seconds() + 0.005));

    /* The wait lasts its tenth of a second: a deadline read from another
     * clock than the one the condition variable counts on would come back
     * at once, or never. */
    bool idle = false;
    const double wait_start = monotonic_seconds();
    RECEIVER_CHECK(frame_mailbox_acquire_next(session.mailbox, &idle) == NULL);
    const double waited = monotonic_seconds() - wait_start;
    RECEIVER_CHECK(idle);
    RECEIVER_CHECK(waited >= 0.09 && waited < 2.0);
    RECEIVER_CHECK(!stats_of(&session).closed);

    /* A frame clears the flag again. */
    RECEIVER_CHECK(send_delta(&session, 0u, FRAME_FOURCC_YUVF, 0u));
    session_hang_up(&session);
    frame_mailbox_receive(session.mailbox);
    struct frame_slot *slot =
        frame_mailbox_acquire_next(session.mailbox, &idle);
    RECEIVER_CHECK(slot != NULL && !idle);
    frame_mailbox_release_display(session.mailbox, slot);
    session_close(&session);
    return 0;
}

/* SIGTERM: nothing is read and nobody waits. */
static int test_the_stop_flag_ends_every_wait(void)
{
    volatile sig_atomic_t stopped = 1;
    struct session session;
    RECEIVER_CHECK(session_open(&session, &stopped, NULL) == 0);
    RECEIVER_CHECK(send_delta(&session, 0u, FRAME_FOURCC_YUVF, 0u));
    frame_mailbox_receive(session.mailbox);

    const struct frame_mailbox_stats stats = stats_of(&session);
    RECEIVER_CHECK(stats.closed && !stats.failed);
    RECEIVER_CHECK(stats.received_frames == 0u);
    RECEIVER_CHECK(frame_mailbox_acquire_next(session.mailbox, NULL) == NULL);
    RECEIVER_CHECK(!frame_mailbox_wait_ready_until(
        session.mailbox, monotonic_seconds() + 60.0));
    session_close(&session);
    return 0;
}

/* The display side ends the session while the receiver waits for a slot. */
static int test_closing_releases_a_receiver_that_waits_for_a_slot(void)
{
    struct session session;
    RECEIVER_CHECK(session_open(&session, &never_stopped, NULL) == 0);
    for (uint64_t id = 0; id <= FRAME_MAILBOX_SLOTS; ++id) {
        RECEIVER_CHECK(send_delta(&session, id, FRAME_FOURCC_YUVF, 0u));
    }

    pthread_t receiver;
    RECEIVER_CHECK(pthread_create(&receiver, NULL, frame_mailbox_receive,
                                  session.mailbox) == 0);
    /* All three slots fill; the fourth frame stays in the socket. */
    while (stats_of(&session).ready_count < FRAME_MAILBOX_SLOTS) {
        RECEIVER_CHECK(!stats_of(&session).closed);
        const struct timespec pause = {.tv_nsec = 1000000L};
        (void)nanosleep(&pause, NULL);
    }
    frame_mailbox_close(session.mailbox, false);
    RECEIVER_CHECK(pthread_join(receiver, NULL) == 0);

    const struct frame_mailbox_stats stats = stats_of(&session);
    RECEIVER_CHECK(stats.closed && !stats.failed);
    RECEIVER_CHECK(stats.received_frames == FRAME_MAILBOX_SLOTS);
    session_close(&session);
    return 0;
}

int idisplay_receiver_self_test(void)
{
    /* A receiver that waits for a record or a slot that never comes would
     * hang the job. SIGALRM ends the process instead; the whole run takes
     * about a fifth of a second. */
    alarm(30);
    const int failed =
        test_cursor_and_stop() ||
        test_format_is_fixed_by_the_first_frame() ||
        test_frames_come_out_in_arrival_order() ||
        test_a_skipped_frame_id_is_counted() ||
        test_a_record_cut_short_fails_the_session() ||
        test_an_idle_mailbox_hands_control_back() ||
        test_the_stop_flag_ends_every_wait() ||
        test_closing_releases_a_receiver_that_waits_for_a_slot();
    alarm(0);
    return failed;
}

#ifdef IDISPLAY_RECEIVER_TEST_MAIN
int main(void)
{
    if (idisplay_receiver_self_test() != 0) {
        return 1;
    }
    puts("imac5k receiver tests passed");
    return 0;
}
#endif
