#include "return_link.h"
#include "proto.h"
#include <errno.h>
#include <poll.h>
#include <pthread.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <unistd.h>

struct message { size_t size; uint8_t bytes[4096]; };
struct fifo {
    struct message *items;
    unsigned capacity, head, count;
};
struct tb_return_link {
    int fd, stopped;
    pthread_t thread;
    pthread_mutex_t mutex;
    pthread_cond_t ready;
    struct message commands[32], audio[4];
    struct fifo control, microphone;
    uint8_t *camera;
    size_t camera_size;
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
    pthread_mutex_lock(&l->mutex);
    while (!l->stopped) {
        struct fifo *q = l->control.count ? &l->control : &l->microphone;
        struct message m;
        uint8_t *camera = NULL;
        size_t size;
        if (q->count) {
            m = q->items[q->head];
            q->head = (q->head + 1) % q->capacity;
            q->count--;
            size = m.size;
        } else if (l->camera) {
            camera = l->camera;
            size = l->camera_size;
            l->camera = NULL;
        } else {
            pthread_cond_wait(&l->ready, &l->mutex);
            continue;
        }
        pthread_mutex_unlock(&l->mutex);
        int failed = write_message(l->fd, camera ? camera : m.bytes, size);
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
    l->control = (struct fifo){ .items = l->commands, .capacity = 32 };
    l->microphone = (struct fifo){ .items = l->audio, .capacity = 4 };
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
    free(l->camera);
    pthread_cond_destroy(&l->ready);
    pthread_mutex_destroy(&l->mutex);
    free(l);
}

void tb_return_send_camera(struct tb_return_link *l, const uint8_t *jpeg, size_t size) {
    if (!l || !size || size > TB_CAMERA_FRAME_MAX) return;
    uint8_t *packet = malloc(TB_HDR_BYTES + size);
    if (!packet) return;
    size_t payload = size + 1;
    packet[0] = 0;
    packet[1] = (uint8_t)(payload >> 16);
    packet[2] = (uint8_t)(payload >> 8);
    packet[3] = (uint8_t)payload;
    packet[4] = TB_PKT_CAMERA_FRAME;
    memcpy(packet + TB_HDR_BYTES, jpeg, size);
    pthread_mutex_lock(&l->mutex);
    free(l->camera);
    l->camera = packet;
    l->camera_size = TB_HDR_BYTES + size;
    pthread_cond_signal(&l->ready);
    pthread_mutex_unlock(&l->mutex);
}

void tb_return_clear_camera(struct tb_return_link *l) {
    if (!l) return;
    pthread_mutex_lock(&l->mutex);
    free(l->camera);
    l->camera = NULL;
    pthread_mutex_unlock(&l->mutex);
}

int tb_return_send(struct tb_return_link *l, const uint8_t *packet, size_t size) {
    if (!l || size < TB_HDR_BYTES || size > sizeof(l->commands[0].bytes)) return -1;
    pthread_mutex_lock(&l->mutex);
    struct fifo *q = packet[4] == TB_PKT_MIC_FRAME ? &l->microphone : &l->control;
    if (q->count == q->capacity && q == &l->microphone) {
        q->head = (q->head + 1) % q->capacity;
        q->count--;
    }
    if (q->count == q->capacity || l->stopped) {
        /* Losing a key-up would leave the sender in the wrong state. */
        shutdown(l->fd, SHUT_RDWR);
        pthread_mutex_unlock(&l->mutex);
        return -1;
    }
    struct message *m = &q->items[(q->head + q->count) % q->capacity];
    memcpy(m->bytes, packet, size);
    m->size = size;
    q->count++;
    pthread_cond_signal(&l->ready);
    pthread_mutex_unlock(&l->mutex);
    return 0;
}
