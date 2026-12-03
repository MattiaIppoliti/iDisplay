#define _POSIX_C_SOURCE 200809L

#include "imac5k-overlay.h"

#include <cairo.h>
#include <errno.h>
#include <sys/mman.h>
#include <time.h>
#include <xf86drm.h>
#include <xf86drmMode.h>

static bool create_buffer(struct monitoros_overlay *overlay, int fd, uint32_t width, uint32_t height)
{
    struct drm_mode_create_dumb request = { .width = width, .height = height, .bpp = 32 };
    if (drmIoctl(fd, DRM_IOCTL_MODE_CREATE_DUMB, &request) != 0) return false;

    *overlay = (struct monitoros_overlay){
        .fd = fd, .handle = request.handle, .pitch = request.pitch, .size = request.size,
    };
    struct drm_mode_map_dumb map = { .handle = request.handle };
    if (drmIoctl(fd, DRM_IOCTL_MODE_MAP_DUMB, &map) == 0) {
        void *pixels = mmap(NULL, request.size, PROT_READ | PROT_WRITE, MAP_SHARED, fd, map.offset);
        if (pixels != MAP_FAILED) {
            overlay->pixels = pixels;
            return true;
        }
    }
    monitoros_overlay_destroy(overlay);
    return false;
}

void monitoros_overlay_destroy(struct monitoros_overlay *overlay)
{
    if (overlay->fb) drmModeRmFB(overlay->fd, overlay->fb);
    if (overlay->pixels) munmap(overlay->pixels, overlay->size);
    if (overlay->handle) {
        struct drm_mode_destroy_dumb request = { .handle = overlay->handle };
        drmIoctl(overlay->fd, DRM_IOCTL_MODE_DESTROY_DUMB, &request);
    }
    *overlay = (struct monitoros_overlay){0};
}

bool monitoros_cursor_init(struct monitoros_overlay *cursor, int fd, uint32_t crtc)
{
    if (!create_buffer(cursor, fd, 64, 64)) return false;
    cairo_surface_t *surface = cairo_image_surface_create_for_data(
        cursor->pixels, CAIRO_FORMAT_ARGB32, 64, 64, (int)cursor->pitch);
    cairo_t *context = cairo_create(surface);
    cairo_set_operator(context, CAIRO_OPERATOR_CLEAR);
    cairo_paint(context);
    cairo_set_operator(context, CAIRO_OPERATOR_OVER);
    cairo_move_to(context, 2, 2);
    cairo_line_to(context, 2, 39);
    cairo_line_to(context, 11, 30);
    cairo_line_to(context, 18, 45);
    cairo_line_to(context, 24, 42);
    cairo_line_to(context, 17, 27);
    cairo_line_to(context, 30, 27);
    cairo_close_path(context);
    cairo_set_source_rgb(context, 0, 0, 0);
    cairo_fill_preserve(context);
    cairo_set_source_rgb(context, 1, 1, 1);
    cairo_set_line_width(context, 2);
    cairo_stroke(context);
    const bool drawn = cairo_status(context) == CAIRO_STATUS_SUCCESS;
    cairo_destroy(context);
    cairo_surface_flush(surface);
    cairo_surface_destroy(surface);
    if (drawn && drmModeSetCursor2(fd, crtc, cursor->handle, 64, 64, 2, 2) == 0) {
        cursor->cursor_visible = true;
        monitoros_cursor_hide(cursor, crtc);
        return true;
    }
    monitoros_overlay_destroy(cursor);
    return false;
}

void monitoros_cursor_show(struct monitoros_overlay *cursor, uint32_t crtc, int x, int y)
{
    if (!cursor->handle) return;
    if (drmModeMoveCursor(cursor->fd, crtc, x, y) != 0) return;
    if (!cursor->cursor_visible) {
        cursor->cursor_visible =
            drmModeSetCursor2(cursor->fd, crtc, cursor->handle, 64, 64, 2, 2) == 0;
    }
}

void monitoros_cursor_hide(struct monitoros_overlay *cursor, uint32_t crtc)
{
    if (cursor->handle && cursor->cursor_visible) {
        drmModeSetCursor(cursor->fd, crtc, 0, 0, 0);
        cursor->cursor_visible = false;
    }
}

bool monitoros_overlay_present(struct monitoros_overlay *overlay, int fd,
                               const struct monitoros_scanout_target *target, const char *message)
{
    const uint32_t width = target->mode.hdisplay, height = target->mode.vdisplay;
    if (!create_buffer(overlay, fd, width, height)) return false;

    cairo_surface_t *surface = cairo_image_surface_create_for_data(
        overlay->pixels, CAIRO_FORMAT_RGB24, (int)width, (int)height, (int)overlay->pitch);
    cairo_t *context = cairo_create(surface);
    cairo_set_source_rgb(context, 0.06, 0.07, 0.09);
    cairo_paint(context);
    if (message) {
        cairo_set_source_rgb(context, 0.94, 0.95, 0.97);
        cairo_select_font_face(context, "sans-serif", CAIRO_FONT_SLANT_NORMAL, CAIRO_FONT_WEIGHT_NORMAL);
        cairo_set_font_size(context, 72);
        cairo_text_extents_t extents;
        cairo_text_extents(context, message, &extents);
        cairo_move_to(context, (width - extents.width) / 2 - extents.x_bearing,
                      (height - extents.height) / 2 - extents.y_bearing);
        cairo_show_text(context, message);
    }
    const bool drawn = cairo_status(context) == CAIRO_STATUS_SUCCESS;
    cairo_destroy(context);
    cairo_surface_flush(surface);
    cairo_surface_destroy(surface);

    uint32_t connector = target->connector_id;
    drmModeModeInfo mode = target->mode;
    if (drawn && drmModeAddFB(fd, width, height, 24, 32, overlay->pitch, overlay->handle, &overlay->fb) == 0
        && drmModeSetCrtc(fd, target->crtc_id, overlay->fb, 0, 0, &connector, 1, &mode) == 0)
        return true;

    monitoros_overlay_destroy(overlay);
    return false;
}

void monitoros_show_stop_message(int fd, const struct monitoros_scanout_target *target,
                                 const char *message, const volatile sig_atomic_t *stop)
{
    struct monitoros_overlay overlay = {0};
    if (!monitoros_overlay_present(&overlay, fd, target, message)) return;
    for (int tick = 0; tick < 15 && !*stop; ++tick) {
        const struct timespec delay = { .tv_nsec = 100000000 };
        nanosleep(&delay, NULL);
    }
    drmModeSetCrtc(fd, target->crtc_id, 0, 0, 0, NULL, 0, NULL);
    monitoros_overlay_destroy(&overlay);
}
