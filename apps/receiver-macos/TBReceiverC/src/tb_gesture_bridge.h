#ifndef TB_GESTURE_BRIDGE_H
#define TB_GESTURE_BRIDGE_H

#include <stdint.h>

/* Returns 1 if the receiver's content window is on the active macOS Space
 * (or can't be determined), 0 if it is on a different Space. */
int tb_window_on_active_space(void);

/* Returns 1 while the receiver is the frontmost app on this Mac. */
int tb_receiver_app_is_active(void);
int tb_receiver_pointer_over_content(void);

/* Decodes a keyboard media key (volume, brightness, play) from a system
 * defined event. Returns 1 and fills NX_KEYTYPE and down when it is one. */
int tb_media_key_from_event(const void *cg_event, int *key, int *down);

/* Keep the fullscreen monitor surface above Notification Center while a
 * session is active, restoring the normal window level on Stop/disconnect. */
void tb_receiver_set_monitor_shield(int active);

/* Return the native pixel dimensions of the screen that hosts the receiver
 * window. This avoids treating a windowed SDL drawable as the panel size. */
int tb_receiver_content_display_pixels(uint32_t *width, uint32_t *height);

#endif
