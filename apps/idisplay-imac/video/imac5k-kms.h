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

/* The connector's "max bpc" property, the deepest colour the kernel may put
 * on the link. Raises it to at least `wanted` (within the property's range):
 * returns 1 with the old value in *previous when it changed it, 0 when the
 * connector has no such property or already allows that much, -1 with errno
 * when the kernel refused. */
int idisplay_raise_max_bpc(int fd, uint32_t connector_id, uint64_t wanted,
                           uint64_t *previous);
/* Sets "max bpc" back to a value idisplay_raise_max_bpc returned. */
int idisplay_set_max_bpc(int fd, uint32_t connector_id, uint64_t value);

#endif
