/* net.h — POSIX socket server + packet parser.
 * No ObjC, no ARC, no autoreleasepool. Pure C.
 */

#ifndef TB_NET_H
#define TB_NET_H

#include <stdint.h>
#include <stddef.h>

/* Packet callback: called for each complete packet parsed from the stream. */
typedef void (*tb_pkt_cb)(uint8_t type, const uint8_t *payload, size_t len, void *ud);
typedef int (*tb_parser_yield_cb)(void *ud);

/* Streaming packet parser (handles fragmented TCP reads). */
struct tb_parser {
    uint8_t   *buf;
    size_t     len;     /* used bytes */
    size_t     cap;     /* allocated capacity */
    tb_pkt_cb  cb;
    void      *ud;
};

void tb_parser_init  (struct tb_parser *p, tb_pkt_cb cb, void *ud);
void tb_parser_free  (struct tb_parser *p);
int  tb_parser_feed  (struct tb_parser *p, const uint8_t *data, size_t n);
/* Cooperative dispatch: 1 = yielded after a packet, 0 = drained, -1 = error.
 * Retains undispatched bytes; call with NULL/0 before reading more data. */
int tb_parser_feed_until(struct tb_parser *p, const uint8_t *data, size_t n,
                         tb_parser_yield_cb should_yield, void *yield_ud);

/* Server: returns listening fd (>=0) or -1 on failure. Non-blocking. */
int  tb_net_listen   (uint16_t port);

/* Accept one client. Returns client fd or -1. Sets non-blocking. */
int  tb_net_accept   (int server_fd);

/* Every IPv4 address a sender could reach this Mac at, read together. An
 * empty string is "none". */
struct tb_addresses {
    char thunderbolt[64]; /* 169.254/16 on a bridge* interface (Thunderbolt Bridge) */
    char usb[64];         /* 169.254/16 on enX/ethX: a direct USB-NCM cable */
    char lan[64];         /* Ethernet's address, or Wi-Fi's without one */
    char ethernet[64];    /* RFC1918. macOS SystemConfiguration says which */
    char wifi[64];        /* interface is which; en0/en1 numbering is not assumed. */
};

void tb_net_read_addresses(struct tb_addresses *out);

/* The address to show and publish: Thunderbolt, then USB, then the local
 * network. NULL when the Mac has none of them. */
const char *tb_addresses_preferred(const struct tb_addresses *a);

int  tb_addresses_equal(const struct tb_addresses *a, const struct tb_addresses *b);

/* Address classifier exposed for hardware-free unit tests. */
int  tb_net_is_link_local_ipv4(const char *host);

#endif
