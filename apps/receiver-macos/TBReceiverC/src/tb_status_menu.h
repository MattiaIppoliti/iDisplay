#ifndef TB_STATUS_MENU_H
#define TB_STATUS_MENU_H

enum tb_status_action {
    TB_STATUS_NONE,
    TB_STATUS_SHOW,
    TB_STATUS_HIDE,
    TB_STATUS_QUIT
};

void tb_status_menu_start(void);
void tb_status_menu_stop(void);
enum tb_status_action tb_status_menu_action(void);
int tb_status_menu_shares_keyboard(void);

#endif
