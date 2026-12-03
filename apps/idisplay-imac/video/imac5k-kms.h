#ifndef IDISPLAY_IMAC5K_KMS_H
#define IDISPLAY_IMAC5K_KMS_H

#include <stdint.h>

#include <xf86drmMode.h>

#include "imac5k-core.h" /* IDISPLAY_WIDTH, IDISPLAY_HEIGHT */

#define IDISPLAY_TILE_WIDTH 2560u

struct idisplay_scanout_target {
    uint32_t connector_id;
    uint32_t crtc_id;
    drmModeModeInfo mode;
};

int idisplay_find_scanout_target(int fd,
                                  struct idisplay_scanout_target *target);
int idisplay_restore_crtc(int fd,
                           const struct idisplay_scanout_target *target,
                           const drmModeCrtc *previous);

#endif
