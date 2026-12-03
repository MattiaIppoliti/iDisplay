#ifndef TB_LINK_READER_H
#define TB_LINK_READER_H
#include "net.h"

struct tb_reader;
/* Return 1 when handled on the reader, 0 to deliver to SDL, -1 to disconnect. */
typedef int (*tb_stream_cb)(uint8_t, const uint8_t *, size_t, void *);
struct tb_reader *tb_reader_start(int fd, tb_stream_cb stream, void *ctx);
void tb_reader_stop(struct tb_reader *r);
int tb_reader_service(struct tb_reader *r, tb_pkt_cb main_packet);
void tb_reader_wait(struct tb_reader *r, unsigned milliseconds);
#endif
