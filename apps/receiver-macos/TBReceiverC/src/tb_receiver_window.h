#ifndef TB_RECEIVER_WINDOW_H
#define TB_RECEIVER_WINDOW_H

void tb_receiver_window_show(void);
void tb_receiver_window_hide(void);
void tb_receiver_window_stop(void);
/* What the dashboard shows while no video is on screen. The strings are
 * borrowed for the call; NULL or "" shows as a dash. */
struct tb_receiver_status {
    const char *address;     /* where a sender finds this Mac */
    const char *status;
    const char *sender;
    const char *panel;
    const char *mode;        /* the stream profile */
    const char *language;
    const char *permissions;
    int connecting;          /* a sender is connected and its first frame is due */
};

/* Redraws only when something in `status` changed since the last call. */
void tb_receiver_window_update(const struct tb_receiver_status *status);

#endif
