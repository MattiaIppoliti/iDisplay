#ifndef TB_STATUS_MENU_H
#define TB_STATUS_MENU_H

enum tb_status_action {
    TB_STATUS_NONE,
    TB_STATUS_SHOW,
    TB_STATUS_HIDE,
    TB_STATUS_QUIT,
    TB_STATUS_CYCLE_LANGUAGE
};

void tb_status_menu_start(void);
/* 1 when iDisplay.app runs this receiver as its display role (it sets
 * IDISPLAY_EMBEDDED=1), 0 for the standalone iDisplay Receiver. */
int  tb_status_menu_is_embedded(void);
void tb_status_menu_stop(void);
enum tb_status_action tb_status_menu_action(void);
void tb_status_menu_set_action(enum tb_status_action action);
void tb_status_menu_activate(void);
void tb_status_menu_set_visible(int visible);
int tb_status_menu_shares_keyboard(void);
void tb_status_menu_set_shares_keyboard(int enabled);
int tb_status_menu_shares_camera(void);
void tb_status_menu_set_camera_available(int available);
/* Inside iDisplay.app: tells the controller whether a sender's picture is
 * on screen, so its window can offer to bring the picture back. */
void tb_status_menu_report_connected(int connected);

#endif
