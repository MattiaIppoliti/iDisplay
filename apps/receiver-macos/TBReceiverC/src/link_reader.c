#include "link_reader.h"
#include <errno.h>
#include <poll.h>
#include <pthread.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <time.h>
#include <unistd.h>

struct packet { struct packet *next; size_t size; uint8_t type, bytes[]; };

struct tb_reader {
    int fd, done, activity;
    pthread_t thread;
    pthread_cond_t changed;
    pthread_mutex_t lock;
    struct packet *first, *last;
    unsigned count;
    size_t bytes;
    tb_stream_cb stream;
    void *ctx;
};

static void finish(struct tb_reader *r) {
    pthread_mutex_lock(&r->lock);
    r->done = 1;
    pthread_cond_broadcast(&r->changed);
    pthread_mutex_unlock(&r->lock);
}

static int finished(void *ctx) {
    struct tb_reader *r = ctx;
    pthread_mutex_lock(&r->lock);
    int done = r->done;
    pthread_mutex_unlock(&r->lock);
    return done;
}

static void packet(uint8_t type, const uint8_t *bytes, size_t size, void *ctx) {
    struct tb_reader *r = ctx;
    int handled = r->stream(type, bytes, size, r->ctx);
    if (handled < 0) { finish(r); return; }
    if (handled) return;
    struct packet *p = malloc(sizeof(*p) + size + 1);
    if (!p) { finish(r); return; }
    p->type = type;
    p->size = size;
    p->next = NULL;
    memcpy(p->bytes, bytes, size);
    p->bytes[size] = 0; /* main-thread JSON parser expects the same sentinel */
    pthread_mutex_lock(&r->lock);
    while (!r->done && (r->count >= 32 || (r->count && r->bytes + size > 4 * 1024 * 1024)))
        pthread_cond_wait(&r->changed, &r->lock);
    if (r->done) free(p);
    else {
        if (r->last) r->last->next = p;
        else r->first = p;
        r->last = p;
        r->count++;
        r->bytes += size;
        pthread_cond_broadcast(&r->changed);
    }
    pthread_mutex_unlock(&r->lock);
}

static void *read_stream(void *ctx) {
    struct tb_reader *r = ctx;
    struct tb_parser parser;
    tb_parser_init(&parser, packet, r);
    uint8_t buffer[64 * 1024];
    while (!finished(r)) {
        struct pollfd p = { .fd = r->fd, .events = POLLIN };
        if (poll(&p, 1, -1) < 0) { if (errno == EINTR) continue; break; }
        ssize_t n = read(r->fd, buffer, sizeof(buffer));
        if (n < 0 && (errno == EAGAIN || errno == EINTR || errno == EWOULDBLOCK)) continue;
        if (n <= 0) break;
        if (tb_parser_feed_until(&parser, buffer, (size_t)n, finished, r) < 0) break;
        pthread_mutex_lock(&r->lock);
        r->activity = 1;
        pthread_cond_broadcast(&r->changed);
        pthread_mutex_unlock(&r->lock);
    }
    finish(r);
    tb_parser_free(&parser);
    return NULL;
}

struct tb_reader *tb_reader_start(int fd, tb_stream_cb stream, void *ctx) {
    struct tb_reader *r = calloc(1, sizeof(*r));
    if (!r) return NULL;
    r->fd = fd;
    r->stream = stream;
    r->ctx = ctx;
    if (pthread_mutex_init(&r->lock, NULL)) goto free_reader;
    if (pthread_cond_init(&r->changed, NULL)) goto free_mutex;
    if (pthread_create(&r->thread, NULL, read_stream, r)) goto free_condition;
    return r;
free_condition:
    pthread_cond_destroy(&r->changed);
free_mutex:
    pthread_mutex_destroy(&r->lock);
free_reader:
    free(r);
    return NULL;
}

int tb_reader_service(struct tb_reader *r, tb_pkt_cb cb) {
    pthread_mutex_lock(&r->lock);
    struct packet *p = r->first;
    int status = r->activity;
    r->activity = 0;
    if (p) {
        r->first = p->next;
        if (!r->first) r->last = NULL;
        r->count--;
        r->bytes -= p->size;
        status = 1;
        pthread_cond_broadcast(&r->changed);
    } else if (r->done) status = -1;
    pthread_mutex_unlock(&r->lock);
    if (p) { cb(p->type, p->bytes, p->size, r->ctx); free(p); }
    return status;
}

void tb_reader_wait(struct tb_reader *r, unsigned milliseconds) {
    struct timespec deadline;
    clock_gettime(CLOCK_REALTIME, &deadline);
    deadline.tv_nsec += (long)milliseconds * 1000000;
    deadline.tv_sec += deadline.tv_nsec / 1000000000;
    deadline.tv_nsec %= 1000000000;
    pthread_mutex_lock(&r->lock);
    if (!r->first && !r->done && !r->activity)
        pthread_cond_timedwait(&r->changed, &r->lock, &deadline);
    pthread_mutex_unlock(&r->lock);
}

void tb_reader_stop(struct tb_reader *r) {
    if (!r) return;
    finish(r);
    shutdown(r->fd, SHUT_RD);
    pthread_join(r->thread, NULL);
    while (r->first) {
        struct packet *next = r->first->next;
        free(r->first);
        r->first = next;
    }
    pthread_cond_destroy(&r->changed);
    pthread_mutex_destroy(&r->lock);
    free(r);
}
