#ifndef TB_RECEIVER_WINDOW_H
#define TB_RECEIVER_WINDOW_H

void tb_receiver_window_show(void);
void tb_receiver_window_hide(void);
void tb_receiver_window_stop(void);
void tb_receiver_window_update(const char *ip, const char *status, const char *sender,
                               const char *panel, const char *mode, const char *language,
                               const char *permissions, int connecting);

#endif
