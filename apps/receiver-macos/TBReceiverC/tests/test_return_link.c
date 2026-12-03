#include "return_link.h"
#include "return_outbox.h"

#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <unistd.h>

static int checks;
static int failures;

#define CHECK(condition) do { \
    checks++; \
    if (!(condition)) { \
        failures++; \
        fprintf(stderr, "FAIL %s:%d: %s\n", __FILE__, __LINE__, #condition); \
    } \
} while (0)

static int read_exact(int fd, uint8_t *out, size_t size) {
    for (size_t pos = 0; pos < size;) {
        ssize_t n = read(fd, out + pos, size - pos);
        if (n <= 0) return -1;
        pos += (size_t)n;
    }
    return 0;
}

/* The order and loss rules, without a thread or a socket. */
static void test_outbox(void) {
    struct tb_outbox *box = calloc(1, sizeof(*box));
    struct tb_return_message *m = calloc(1, sizeof(*m));
    uint8_t *camera = NULL;
    CHECK(box && m);
    if (!box || !m) return;

    CHECK(tb_outbox_pop(box, m, &camera) == 0);

    /* Framing: [BE32 payload + 1][type][payload]. */
    const uint8_t ack[] = {0x21, 0x01, 0x02, 0x03, 0x04};
    const uint8_t framed_ack[] = {0, 0, 0, 6, 0x3F, 0x21, 0x01, 0x02, 0x03, 0x04};
    CHECK(tb_outbox_push(box, TB_PKT_PROBE_ACK, ack, sizeof(ack)) == TB_OUTBOX_QUEUED);
    CHECK(tb_outbox_pop(box, m, &camera) == 1);
    CHECK(camera == NULL && m->size == sizeof(framed_ack) && !memcmp(m->bytes, framed_ack, sizeof(framed_ack)));

    const uint8_t framed_keyframe[] = {0, 0, 0, 1, 0x42};
    CHECK(tb_outbox_push(box, TB_PKT_REQUEST_KEYFRAME, NULL, 0) == TB_OUTBOX_QUEUED);
    CHECK(tb_outbox_pop(box, m, &camera) == 1);
    CHECK(m->size == sizeof(framed_keyframe) && !memcmp(m->bytes, framed_keyframe, sizeof(framed_keyframe)));

    /* A two-byte length: 0x0123 payload bytes plus the type byte. */
    uint8_t wide[0x0123];
    memset(wide, 0xAB, sizeof(wide));
    CHECK(tb_outbox_push(box, TB_PKT_DISPLAY_PROFILE, wide, sizeof(wide)) == TB_OUTBOX_QUEUED);
    CHECK(tb_outbox_pop(box, m, &camera) == 1);
    CHECK(m->size == 5 + sizeof(wide) && m->bytes[0] == 0 && m->bytes[1] == 0 &&
          m->bytes[2] == 0x01 && m->bytes[3] == 0x24 && m->bytes[4] == 0x11 && m->bytes[5] == 0xAB);

    /* The largest message is 4096 bytes on the wire. */
    static uint8_t large[4092];
    CHECK(tb_outbox_push(box, TB_PKT_MIC_FRAME, large, 4092) == TB_OUTBOX_TOO_LARGE);
    CHECK(tb_outbox_push(box, TB_PKT_MIC_FRAME, large, 4091) == TB_OUTBOX_QUEUED);
    CHECK(tb_outbox_pop(box, m, &camera) == 1 && m->size == 4096);

    /* Control leaves before microphone audio, and the camera goes last. */
    const uint8_t first = 1, second = 2;
    camera = malloc(8);
    CHECK(camera != NULL);
    if (camera) {
        memset(camera, 0xCA, 8);
        tb_outbox_set_camera(box, camera, 8);
        camera = NULL;
    }
    CHECK(tb_outbox_push(box, TB_PKT_MIC_FRAME, &first, 1) == TB_OUTBOX_QUEUED);
    CHECK(tb_outbox_push(box, TB_PKT_KEYBOARD_EVENT, &second, 1) == TB_OUTBOX_QUEUED);
    CHECK(tb_outbox_pop(box, m, &camera) == 1 && camera == NULL && m->bytes[4] == TB_PKT_KEYBOARD_EVENT);
    CHECK(tb_outbox_pop(box, m, &camera) == 1 && camera == NULL && m->bytes[4] == TB_PKT_MIC_FRAME);
    CHECK(tb_outbox_pop(box, m, &camera) == 1 && camera != NULL && m->size == 8 && camera[0] == 0xCA);
    free(camera);
    camera = NULL;
    CHECK(tb_outbox_pop(box, m, &camera) == 0);

    /* Microphone audio keeps the newest four frames. */
    for (uint8_t i = 1; i <= 6; i++) {
        CHECK(tb_outbox_push(box, TB_PKT_MIC_FRAME, &i, 1) == TB_OUTBOX_QUEUED);
    }
    for (uint8_t expected = 3; expected <= 6; expected++) {
        CHECK(tb_outbox_pop(box, m, &camera) == 1 && m->bytes[5] == expected);
    }
    CHECK(tb_outbox_pop(box, m, &camera) == 0);

    /* Control is lossless: the 33rd unsent message is refused, the 32 stay. */
    for (uint8_t i = 0; i < 32; i++) {
        CHECK(tb_outbox_push(box, TB_PKT_KEYBOARD_EVENT, &i, 1) == TB_OUTBOX_QUEUED);
    }
    CHECK(tb_outbox_push(box, TB_PKT_KEYBOARD_EVENT, &first, 1) == TB_OUTBOX_FULL);
    for (uint8_t expected = 0; expected < 32; expected++) {
        CHECK(tb_outbox_pop(box, m, &camera) == 1 && m->bytes[5] == expected);
    }
    CHECK(tb_outbox_pop(box, m, &camera) == 0);

    /* A newer camera frame replaces the unsent one; clearing drops it. */
    uint8_t *old_frame = malloc(4), *new_frame = malloc(4);
    CHECK(old_frame && new_frame);
    if (old_frame && new_frame) {
        new_frame[0] = 0x77;
        tb_outbox_set_camera(box, old_frame, 4);
        tb_outbox_set_camera(box, new_frame, 4);
        CHECK(tb_outbox_pop(box, m, &camera) == 1 && camera == new_frame);
        tb_outbox_set_camera(box, camera, 4);
        camera = NULL;
        tb_outbox_set_camera(box, NULL, 0);
        CHECK(tb_outbox_pop(box, m, &camera) == 0);
    }

    free(m);
    free(box);
}

/* The same bytes through the writer thread and a real socket. */
static void test_link_writes_framed_messages(void) {
    int pair[2];
    CHECK(socketpair(AF_UNIX, SOCK_STREAM, 0, pair) == 0);
    struct tb_return_link *link = tb_return_start(pair[0]);
    CHECK(link != NULL);
    if (!link) return;

    const uint8_t ack[] = {0x21, 0, 0, 0, 7};
    CHECK(tb_return_send(link, TB_PKT_PROBE_ACK, ack, sizeof(ack)) == 0);
    uint8_t got[16];
    const uint8_t framed_ack[] = {0, 0, 0, 6, 0x3F, 0x21, 0, 0, 0, 7};
    CHECK(read_exact(pair[1], got, sizeof(framed_ack)) == 0 && !memcmp(got, framed_ack, sizeof(framed_ack)));

    CHECK(tb_return_send(link, TB_PKT_REQUEST_KEYFRAME, NULL, 0) == 0);
    const uint8_t framed_keyframe[] = {0, 0, 0, 1, 0x42};
    CHECK(read_exact(pair[1], got, sizeof(framed_keyframe)) == 0 && !memcmp(got, framed_keyframe, sizeof(framed_keyframe)));

    const uint8_t jpeg[] = {0xFF, 0xD8, 0xFF, 0xD9};
    tb_return_send_camera(link, jpeg, sizeof(jpeg));
    const uint8_t framed_camera[] = {0, 0, 0, 5, 0x44, 0xFF, 0xD8, 0xFF, 0xD9};
    CHECK(read_exact(pair[1], got, sizeof(framed_camera)) == 0 && !memcmp(got, framed_camera, sizeof(framed_camera)));

    static uint8_t large[4092];
    CHECK(tb_return_send(link, TB_PKT_MIC_FRAME, large, sizeof(large)) == -1);
    CHECK(tb_return_send(NULL, TB_PKT_REQUEST_KEYFRAME, NULL, 0) == -1);

    tb_return_stop(link);
    close(pair[0]);
    close(pair[1]);
}

/* A sender that stops reading must not stall the receiver: the control queue
 * fills, the link gives up, and stop still joins the writer. */
static void test_link_gives_up_on_a_stalled_peer(void) {
    int pair[2];
    CHECK(socketpair(AF_UNIX, SOCK_STREAM, 0, pair) == 0);
    struct tb_return_link *link = tb_return_start(pair[0]);
    CHECK(link != NULL);
    if (!link) return;

    static uint8_t payload[4091];
    int refused = 0;
    for (int i = 0; i < 200 && !refused; i++) {
        refused = tb_return_send(link, TB_PKT_DISPLAY_TWEAKS, payload, sizeof(payload)) < 0;
    }
    CHECK(refused);
    CHECK(tb_return_send(link, TB_PKT_REQUEST_KEYFRAME, NULL, 0) == -1);

    tb_return_stop(link);
    close(pair[0]);
    close(pair[1]);
}

int main(void) {
    /* The receiver ignores SIGPIPE too; a closed link is reported by write(). */
    signal(SIGPIPE, SIG_IGN);
    test_outbox();
    test_link_writes_framed_messages();
    test_link_gives_up_on_a_stalled_peer();
    if (failures) {
        fprintf(stderr, "return link tests: %d checks, %d failures\n", checks, failures);
        return 1;
    }
    printf("return link tests: %d checks, 0 failures\n", checks);
    return 0;
}
