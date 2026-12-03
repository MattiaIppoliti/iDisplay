#ifndef TB_RETURN_LINK_H
#define TB_RETURN_LINK_H
#include <stddef.h>
#include <stdint.h>

struct tb_return_link;
void tb_return_send_camera(struct tb_return_link *link, const uint8_t *jpeg, size_t size);
void tb_return_clear_camera(struct tb_return_link *link);
/* The session owns fd. Stop joins the writer before fd can be reused. */
struct tb_return_link *tb_return_start(int fd);
void tb_return_stop(struct tb_return_link *link);
int tb_return_send(struct tb_return_link *link, const uint8_t *packet, size_t size);
#endif
