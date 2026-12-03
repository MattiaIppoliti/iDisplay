/* stop_reason.h: monitorOS addition.
 *
 * A monitorOS sender puts a "reason" string in its TEARDOWN JSON. The
 * receiver turns it into a language key so the idle screen says why the
 * picture went away instead of a generic "session closed". Senders that send
 * no reason (TargetBridge) keep the original message. */

#ifndef TB_STOP_REASON_H
#define TB_STOP_REASON_H

#include <string.h>

#define TB_STOP_KEY_CLOSED_BY_SENDER "receiver.status.session_closed_by_sender"
#define TB_STOP_KEY_CONNECTION_LOST  "receiver.stop.connection_lost"

static inline const char *tb_stop_reason_key(const char *reason) {
    if (!reason || reason[0] == '\0') return TB_STOP_KEY_CLOSED_BY_SENDER;
    if (strcmp(reason, "asleep") == 0) return "receiver.stop.asleep";
    if (strcmp(reason, "stopped") == 0) return "receiver.stop.stopped";
    if (strcmp(reason, "quit") == 0) return "receiver.stop.quit";
    if (strcmp(reason, "capture_failed") == 0) return "receiver.stop.capture_failed";
    return TB_STOP_KEY_CLOSED_BY_SENDER;
}

#endif
