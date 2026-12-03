#ifndef TB_RETURN_LINK_H
#define TB_RETURN_LINK_H
#include <stddef.h>
#include <stdint.h>

/* The receiver's side of the return path: everything it sends back to the
 * sender goes through here. A writer thread owns the socket's write half, so
 * callers on any thread never block on the network. */
struct tb_return_link;

/* The session owns fd. Stop joins the writer before fd can be reused. */
struct tb_return_link *tb_return_start(int fd);
void tb_return_stop(struct tb_return_link *link);

/* Queues one message; the link frames it as [BE32 length][type][payload].
 * TB_PKT_MIC_FRAME keeps only the newest four frames. Every other type is
 * lossless: when 32 are still unsent, or the link has failed, the socket is
 * shut down and -1 returned, because a lost key-up would leave the sender in
 * the wrong state. A payload above 4091 bytes returns -1 and sends nothing.
 * Returns 0 once queued. Safe from any thread; a NULL link returns -1. */
int tb_return_send(struct tb_return_link *link, uint8_t type, const void *payload, size_t size);

/* One JPEG as TB_PKT_CAMERA_FRAME. A newer frame replaces an unsent one. */
void tb_return_send_camera(struct tb_return_link *link, const uint8_t *jpeg, size_t size);
void tb_return_clear_camera(struct tb_return_link *link);
#endif
