#ifndef IDISPLAY_IMAC5K_OVERLAY_H
#define IDISPLAY_IMAC5K_OVERLAY_H

#include <stdbool.h>
#include <signal.h>
#include <stdint.h>

#include "imac5k-kms.h"

struct idisplay_overlay {
    int fd;
    uint32_t handle;
    uint32_t fb;
    uint32_t pitch;
    uint64_t size;
    void *pixels;
    bool cursor_visible;
};

bool idisplay_cursor_init(struct idisplay_overlay *cursor, int fd, uint32_t crtc);
void idisplay_cursor_show(struct idisplay_overlay *cursor, uint32_t crtc, int x, int y);
void idisplay_cursor_hide(struct idisplay_overlay *cursor, uint32_t crtc);
void idisplay_overlay_destroy(struct idisplay_overlay *overlay);
bool idisplay_overlay_present(struct idisplay_overlay *overlay, int fd,
                               const struct idisplay_scanout_target *target, const char *message);
void idisplay_show_stop_message(int fd, const struct idisplay_scanout_target *target,
                                 const char *message, const volatile sig_atomic_t *stop);

#endif
