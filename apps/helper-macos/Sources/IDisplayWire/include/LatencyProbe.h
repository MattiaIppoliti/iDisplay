#ifndef IDS_LATENCY_PROBE_H
#define IDS_LATENCY_PROBE_H
#include <stdint.h>
#include <stddef.h>
#include <string.h>

/* Stamps are opaque to the remote host. Only the originating monotonic
 * clock interprets an echo. Unsigned subtraction also works across wrap. */
struct ids_latency {
    uint32_t values[64];
    uint32_t last_stamp, outstanding[64];
    uint64_t offered, acknowledged;
};
static inline uint32_t ids_probe_start(struct ids_latency *p, uint32_t now) {
    if (!now || (p->offered && now - p->last_stamp < 500)) return 0;
    p->outstanding[p->offered++ % 64] = now;
    p->last_stamp = now;
    return now;
}
static inline int ids_probe_echo(struct ids_latency *p, uint32_t stamp, uint32_t now) {
    if (!stamp) return 0;
    for (size_t i = 0; i < 64; i++) {
        if (p->outstanding[i] == stamp) {
            p->outstanding[i] = 0;
            p->values[p->acknowledged++ % 64] = now - stamp;
            return 1;
        }
    }
    return 0;
}
static inline uint32_t ids_probe_percentile(const struct ids_latency *p, unsigned percent) {
    uint32_t sorted[64];
    size_t n = p->acknowledged < 64 ? (size_t)p->acknowledged : 64;
    if (!n || !percent || percent > 100) return 0;
    for (size_t i = 0; i < n; i++) {
        size_t j = i;
        while (j && sorted[j-1] > p->values[i]) { sorted[j] = sorted[j-1]; j--; }
        sorted[j] = p->values[i];
    }
    return sorted[(n * percent + 99) / 100 - 1];
}
#endif
