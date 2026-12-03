#include "return_link.h"
#include "proto.h"
#include "return_outbox.h"
#include <errno.h>
#include <poll.h>
#include <pthread.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <unistd.h>

struct tb_return_link {
    int fd, stopped;
    pthread_t thread;
    pthread_mutex_t mutex;
    pthread_cond_t ready;
    struct tb_outbox outbox;
};

static int write_message(int fd, const uint8_t *bytes, size_t size) {
    for (size_t pos = 0; pos < size;) {
        ssize_t n = write(fd, bytes + pos, size - pos);
        if (n > 0) { pos += (size_t)n; continue; }
        if (n < 0 && errno == EINTR) continue;
        if (n < 0 && (errno == EAGAIN || errno == EWOULDBLOCK)) {
            struct pollfd p = { .fd = fd, .events = POLLOUT };
            if (poll(&p, 1, 2000) > 0 && (p.revents & POLLOUT)) continue;
        }
        return -1;
    }
    return 0;
}

static void *writer(void *arg) {
    struct tb_return_link *l = arg;
    struct tb_return_message m;
    pthread_mutex_lock(&l->mutex);
    while (!l->stopped) {
        uint8_t *camera = NULL;
        if (!tb_outbox_pop(&l->outbox, &m, &camera)) {
            pthread_cond_wait(&l->ready, &l->mutex);
            continue;
        }
        pthread_mutex_unlock(&l->mutex);
        int failed = write_message(l->fd, camera ? camera : m.bytes, m.size);
        free(camera);
        pthread_mutex_lock(&l->mutex);
        if (failed) {
            l->stopped = 1;
            shutdown(l->fd, SHUT_RDWR);
        }
    }
    pthread_mutex_unlock(&l->mutex);
    return NULL;
}

struct tb_return_link *tb_return_start(int fd) {
    struct tb_return_link *l = calloc(1, sizeof(*l));
    if (!l) return NULL;
    l->fd = fd;
    if (pthread_mutex_init(&l->mutex, NULL)) goto free_link;
    if (pthread_cond_init(&l->ready, NULL)) goto free_mutex;
    if (pthread_create(&l->thread, NULL, writer, l)) goto free_condition;
    return l;
free_condition:
    pthread_cond_destroy(&l->ready);
free_mutex:
    pthread_mutex_destroy(&l->mutex);
free_link:
    free(l);
    return NULL;
}

void tb_return_stop(struct tb_return_link *l) {
    if (!l) return;
    pthread_mutex_lock(&l->mutex);
    l->stopped = 1;
    shutdown(l->fd, SHUT_RDWR);
    pthread_cond_signal(&l->ready);
    pthread_mutex_unlock(&l->mutex);
    pthread_join(l->thread, NULL);
    tb_outbox_set_camera(&l->outbox, NULL, 0);
    pthread_cond_destroy(&l->ready);
    pthread_mutex_destroy(&l->mutex);
    free(l);
}

void tb_return_send_camera(struct tb_return_link *l, const uint8_t *jpeg, size_t size) {
    if (!l || !size || size > TB_CAMERA_FRAME_MAX) return;
    uint8_t *packet = malloc(TB_HDR_BYTES + size);
    if (!packet) return;
    tb_frame_header(packet, TB_PKT_CAMERA_FRAME, size);
    memcpy(packet + TB_HDR_BYTES, jpeg, size);
    pthread_mutex_lock(&l->mutex);
    tb_outbox_set_camera(&l->outbox, packet, TB_HDR_BYTES + size);
    pthread_cond_signal(&l->ready);
    pthread_mutex_unlock(&l->mutex);
}

void tb_return_clear_camera(struct tb_return_link *l) {
    if (!l) return;
    pthread_mutex_lock(&l->mutex);
    tb_outbox_set_camera(&l->outbox, NULL, 0);
    pthread_mutex_unlock(&l->mutex);
}

int tb_return_send(struct tb_return_link *l, uint8_t type, const void *payload, size_t size) {
    if (!l) return -1;
    pthread_mutex_lock(&l->mutex);
    enum tb_outbox_result result = tb_outbox_push(&l->outbox, type, payload, size);
    if (result == TB_OUTBOX_TOO_LARGE) {
        pthread_mutex_unlock(&l->mutex);
        return -1;
    }
    if (result == TB_OUTBOX_FULL || l->stopped) {
        /* Losing a key-up would leave the sender in the wrong state, so the
         * link ends here: every later send is refused as well. */
        l->stopped = 1;
        shutdown(l->fd, SHUT_RDWR);
        pthread_cond_signal(&l->ready);
        pthread_mutex_unlock(&l->mutex);
        return -1;
    }
    pthread_cond_signal(&l->ready);
    pthread_mutex_unlock(&l->mutex);
    return 0;
}
