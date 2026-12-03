#ifndef MONITOROS_IMAC5K_OVERLAY_H
#define MONITOROS_IMAC5K_OVERLAY_H

#include <stdbool.h>
#include <signal.h>
#include <stdint.h>

#include "imac5k-kms.h"

struct monitoros_overlay {
    int fd;
    uint32_t handle;
    uint32_t fb;
    uint32_t pitch;
    uint64_t size;
    void *pixels;
    bool cursor_visible;
};

bool monitoros_cursor_init(struct monitoros_overlay *cursor, int fd, uint32_t crtc);
void monitoros_cursor_show(struct monitoros_overlay *cursor, uint32_t crtc, int x, int y);
void monitoros_cursor_hide(struct monitoros_overlay *cursor, uint32_t crtc);
void monitoros_overlay_destroy(struct monitoros_overlay *overlay);
bool monitoros_overlay_present(struct monitoros_overlay *overlay, int fd,
                               const struct monitoros_scanout_target *target, const char *message);
void monitoros_show_stop_message(int fd, const struct monitoros_scanout_target *target,
                                 const char *message, const volatile sig_atomic_t *stop);

#endif
