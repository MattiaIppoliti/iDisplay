/* return_outbox.h: what waits to go back to the sender, and in which order.
 *
 * Three kinds of traffic share the return path and each has its own loss rule:
 *   control    lossless, 32 messages. Losing a key-up would leave the sender
 *              with a stuck key, so a full queue is an error for the caller.
 *   microphone newest four frames. Old audio is worthless; drop the oldest.
 *   camera     one frame. A newer frame replaces the unsent one.
 * Control leaves first, then microphone, then camera.
 *
 * No thread and no socket here: return_link.c serialises every call and does
 * the writing. This header is that file's internal seam, shared only with its
 * test. */

#ifndef TB_RETURN_OUTBOX_H
#define TB_RETURN_OUTBOX_H

#include <stddef.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>

#include "proto.h"

/* Wire size of the largest queued message, header included. */
#define TB_RETURN_MESSAGE_MAX 4096u
#define TB_RETURN_CONTROL_CAPACITY 32u
#define TB_RETURN_MICROPHONE_CAPACITY 4u

enum tb_outbox_result {
    TB_OUTBOX_QUEUED = 0,
    TB_OUTBOX_TOO_LARGE = -1,
    TB_OUTBOX_FULL = -2
};

struct tb_return_message { size_t size; uint8_t bytes[TB_RETURN_MESSAGE_MAX]; };
struct tb_return_fifo { unsigned head, count; };

/* Zero-initialised is empty. */
struct tb_outbox {
    struct tb_return_message commands[TB_RETURN_CONTROL_CAPACITY];
    struct tb_return_message audio[TB_RETURN_MICROPHONE_CAPACITY];
    struct tb_return_fifo control, microphone;
    uint8_t *camera;
    size_t camera_size;
};

/* [4 bytes big-endian length][1 byte type]; the length counts type + payload. */
static inline void tb_frame_header(uint8_t header[TB_HDR_BYTES], uint8_t type, size_t payload_size) {
    const uint32_t length = (uint32_t)payload_size + 1u;
    header[0] = (uint8_t)(length >> 24);
    header[1] = (uint8_t)(length >> 16);
    header[2] = (uint8_t)(length >> 8);
    header[3] = (uint8_t)length;
    header[4] = type;
}

static inline enum tb_outbox_result tb_outbox_push(struct tb_outbox *box, uint8_t type,
                                                   const void *payload, size_t size) {
    if (size > TB_RETURN_MESSAGE_MAX - TB_HDR_BYTES) return TB_OUTBOX_TOO_LARGE;
    const int audio = type == TB_PKT_MIC_FRAME;
    struct tb_return_fifo *q = audio ? &box->microphone : &box->control;
    struct tb_return_message *items = audio ? box->audio : box->commands;
    const unsigned capacity = audio ? TB_RETURN_MICROPHONE_CAPACITY : TB_RETURN_CONTROL_CAPACITY;
    if (q->count == capacity) {
        if (!audio) return TB_OUTBOX_FULL;
        q->head = (q->head + 1) % capacity;
        q->count--;
    }
    struct tb_return_message *m = &items[(q->head + q->count) % capacity];
    tb_frame_header(m->bytes, type, size);
    if (size) memcpy(m->bytes + TB_HDR_BYTES, payload, size);
    m->size = TB_HDR_BYTES + size;
    q->count++;
    return TB_OUTBOX_QUEUED;
}

/* Takes ownership of a framed, malloc'd camera packet; NULL drops the unsent one. */
static inline void tb_outbox_set_camera(struct tb_outbox *box, uint8_t *packet, size_t size) {
    free(box->camera);
    box->camera = packet;
    box->camera_size = packet ? size : 0;
}

/* Returns 0 when nothing waits. Otherwise 1: a control or microphone message
 * is copied into *out, or, for a camera frame, *camera receives the packet
 * (the caller frees it) and out->size its length. */
static inline int tb_outbox_pop(struct tb_outbox *box, struct tb_return_message *out, uint8_t **camera) {
    *camera = NULL;
    const int audio = !box->control.count;
    struct tb_return_fifo *q = audio ? &box->microphone : &box->control;
    if (q->count) {
        const unsigned capacity = audio ? TB_RETURN_MICROPHONE_CAPACITY : TB_RETURN_CONTROL_CAPACITY;
        const struct tb_return_message *m = &(audio ? box->audio : box->commands)[q->head];
        out->size = m->size;
        memcpy(out->bytes, m->bytes, m->size);
        q->head = (q->head + 1) % capacity;
        q->count--;
        return 1;
    }
    if (!box->camera) return 0;
    *camera = box->camera;
    out->size = box->camera_size;
    box->camera = NULL;
    box->camera_size = 0;
    return 1;
}

#endif
