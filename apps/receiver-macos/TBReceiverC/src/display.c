/* display.c — SDL2 NV12 renderer.
 *
 * On macOS we allow renderer selection/override, but keep OpenGL as the
 * default safe backend because Metal can flicker on some Tahoe-era systems.
 * SDL_PIXELFORMAT_NV12 + SDL_UpdateNVTexture lets us upload YUV planes
 * directly to GPU; the shader does YUV→RGB conversion on the GPU.
 */

#include "proto.h"
#include "display.h"
#include "tb_i18n.h"
#include "tb_gesture_bridge.h"
#include "tb_receiver_window.h"
#include "tb_status_menu.h"

#include <CoreFoundation/CoreFoundation.h>
#include <CoreGraphics/CoreGraphics.h>
#include <SDL.h>
#include <dlfcn.h>

#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#ifndef TB_RECEIVER_VERSION
#define TB_RECEIVER_VERSION "3.6.1"
#endif

#ifndef TB_RECEIVER_BUILD
#define TB_RECEIVER_BUILD "dev"
#endif

struct tb_display {
    SDL_Window   *win;
    SDL_Renderer *ren;
    SDL_Texture  *tex;
    int           tex_w, tex_h;
    int           quit;
    int           preferred_fullscreen;
    int           is_connected;
    int           input_capture_active;
    int           keyboard_capture_active;
    int           input_intercept_active;
    struct tb_input_queue input_queue;
    uint32_t      last_target_switch_tick;
    uint32_t      last_space_switch_tick;
    uint32_t      last_space_gesture_tick;
    int           space_gesture_accum_x;
    int           cursor_x, cursor_y;
    int           cursor_source_w, cursor_source_h;
    int           cursor_visible;
    int           cursor_type;
    int           cursor_large;
    int           cursor_dirty;
    /* The sender's own cursor bitmap; NULL draws the built-in shapes. */
    SDL_Texture  *cursor_tex;
    int           cursor_tex_w, cursor_tex_h;
    int           cursor_hot_x, cursor_hot_y;
    int           cursor_ppp_x100;
    int           system_cursor_hidden;
    SDL_Cursor   *blank_cursor;

    int           window_hidden;
    int           native_window;
    uint32_t      cursor_retry_at;
};

static uint16_t tb_disp_mac_keycode_for_sdl_scancode(SDL_Scancode scancode) {
    switch (scancode) {
    case SDL_SCANCODE_A: return 0x00;
    case SDL_SCANCODE_S: return 0x01;
    case SDL_SCANCODE_D: return 0x02;
    case SDL_SCANCODE_F: return 0x03;
    case SDL_SCANCODE_H: return 0x04;
    case SDL_SCANCODE_G: return 0x05;
    case SDL_SCANCODE_Z: return 0x06;
    case SDL_SCANCODE_X: return 0x07;
    case SDL_SCANCODE_C: return 0x08;
    case SDL_SCANCODE_V: return 0x09;
    case SDL_SCANCODE_B: return 0x0B;
    case SDL_SCANCODE_Q: return 0x0C;
    case SDL_SCANCODE_W: return 0x0D;
    case SDL_SCANCODE_E: return 0x0E;
    case SDL_SCANCODE_R: return 0x0F;
    case SDL_SCANCODE_Y: return 0x10;
    case SDL_SCANCODE_T: return 0x11;
    case SDL_SCANCODE_1: return 0x12;
    case SDL_SCANCODE_2: return 0x13;
    case SDL_SCANCODE_3: return 0x14;
    case SDL_SCANCODE_4: return 0x15;
    case SDL_SCANCODE_6: return 0x16;
    case SDL_SCANCODE_5: return 0x17;
    case SDL_SCANCODE_EQUALS: return 0x18;
    case SDL_SCANCODE_9: return 0x19;
    case SDL_SCANCODE_7: return 0x1A;
    case SDL_SCANCODE_MINUS: return 0x1B;
    case SDL_SCANCODE_8: return 0x1C;
    case SDL_SCANCODE_0: return 0x1D;
    case SDL_SCANCODE_RIGHTBRACKET: return 0x1E;
    case SDL_SCANCODE_O: return 0x1F;
    case SDL_SCANCODE_U: return 0x20;
    case SDL_SCANCODE_LEFTBRACKET: return 0x21;
    case SDL_SCANCODE_I: return 0x22;
    case SDL_SCANCODE_P: return 0x23;
    case SDL_SCANCODE_RETURN: return 0x24;
    case SDL_SCANCODE_L: return 0x25;
    case SDL_SCANCODE_J: return 0x26;
    case SDL_SCANCODE_APOSTROPHE: return 0x27;
    case SDL_SCANCODE_K: return 0x28;
    case SDL_SCANCODE_SEMICOLON: return 0x29;
    case SDL_SCANCODE_BACKSLASH: return 0x2A;
    case SDL_SCANCODE_COMMA: return 0x2B;
    case SDL_SCANCODE_SLASH: return 0x2C;
    case SDL_SCANCODE_N: return 0x2D;
    case SDL_SCANCODE_M: return 0x2E;
    case SDL_SCANCODE_PERIOD: return 0x2F;
    case SDL_SCANCODE_TAB: return 0x30;
    case SDL_SCANCODE_SPACE: return 0x31;
    case SDL_SCANCODE_GRAVE: return 0x32;
    case SDL_SCANCODE_BACKSPACE: return 0x33;
    case SDL_SCANCODE_ESCAPE: return 0x35;
    case SDL_SCANCODE_LGUI: return 0x37;
    case SDL_SCANCODE_LSHIFT: return 0x38;
    case SDL_SCANCODE_CAPSLOCK: return 0x39;
    case SDL_SCANCODE_LALT: return 0x3A;
    case SDL_SCANCODE_LCTRL: return 0x3B;
    case SDL_SCANCODE_RSHIFT: return 0x3C;
    case SDL_SCANCODE_RALT: return 0x3D;
    case SDL_SCANCODE_RCTRL: return 0x3E;
    case SDL_SCANCODE_RGUI: return 0x36;
    case SDL_SCANCODE_F17: return 0x40;
    case SDL_SCANCODE_KP_DECIMAL: return 0x41;
    case SDL_SCANCODE_KP_MULTIPLY: return 0x43;
    case SDL_SCANCODE_KP_PLUS: return 0x45;
    case SDL_SCANCODE_NUMLOCKCLEAR: return 0x47;
    case SDL_SCANCODE_KP_DIVIDE: return 0x4B;
    case SDL_SCANCODE_KP_ENTER: return 0x4C;
    case SDL_SCANCODE_KP_MINUS: return 0x4E;
    case SDL_SCANCODE_KP_EQUALS: return 0x51;
    case SDL_SCANCODE_KP_0: return 0x52;
    case SDL_SCANCODE_KP_1: return 0x53;
    case SDL_SCANCODE_KP_2: return 0x54;
    case SDL_SCANCODE_KP_3: return 0x55;
    case SDL_SCANCODE_KP_4: return 0x56;
    case SDL_SCANCODE_KP_5: return 0x57;
    case SDL_SCANCODE_KP_6: return 0x58;
    case SDL_SCANCODE_KP_7: return 0x59;
    case SDL_SCANCODE_F18: return 0x4F;
    case SDL_SCANCODE_F19: return 0x50;
    case SDL_SCANCODE_KP_8: return 0x5B;
    case SDL_SCANCODE_KP_9: return 0x5C;
    case SDL_SCANCODE_F5: return 0x60;
    case SDL_SCANCODE_F6: return 0x61;
    case SDL_SCANCODE_F7: return 0x62;
    case SDL_SCANCODE_F3: return 0x63;
    case SDL_SCANCODE_F8: return 0x64;
    case SDL_SCANCODE_F9: return 0x65;
    case SDL_SCANCODE_F11: return 0x67;
    case SDL_SCANCODE_F13: return 0x69;
    case SDL_SCANCODE_F16: return 0x6A;
    case SDL_SCANCODE_F14: return 0x6B;
    case SDL_SCANCODE_F10: return 0x6D;
    case SDL_SCANCODE_F12: return 0x6F;
    case SDL_SCANCODE_F15: return 0x71;
    case SDL_SCANCODE_INSERT: return 0x72;
    case SDL_SCANCODE_HOME: return 0x73;
    case SDL_SCANCODE_PAGEUP: return 0x74;
    case SDL_SCANCODE_DELETE: return 0x75;
    case SDL_SCANCODE_F4: return 0x76;
    case SDL_SCANCODE_END: return 0x77;
    case SDL_SCANCODE_F2: return 0x78;
    case SDL_SCANCODE_PAGEDOWN: return 0x79;
    case SDL_SCANCODE_F1: return 0x7A;
    case SDL_SCANCODE_LEFT: return 0x7B;
    case SDL_SCANCODE_RIGHT: return 0x7C;
    case SDL_SCANCODE_DOWN: return 0x7D;
    case SDL_SCANCODE_UP: return 0x7E;
    default: return 0xFFFF;
    }
}

static void tb_disp_queue_input_event(struct tb_display *d, const struct tb_input_event *event) {
    if (!d || !event) return;
    (void)tb_input_queue_push(&d->input_queue, event);
}

static void tb_disp_update_system_cursor(struct tb_display *d) {
    Uint32 flags = SDL_GetWindowFlags(d->win);
    const int should_hide = (d->is_connected || d->input_capture_active || d->input_intercept_active) &&
        (flags & SDL_WINDOW_SHOWN) && !(flags & SDL_WINDOW_MINIMIZED) &&
        tb_receiver_app_is_active() && tb_receiver_pointer_over_content();

    if (d->blank_cursor) {
        SDL_Cursor *cursor = should_hide ? d->blank_cursor : SDL_GetDefaultCursor();
        if (SDL_GetCursor() != cursor) SDL_SetCursor(cursor);
    }
    if (SDL_ShowCursor(SDL_QUERY) != (should_hide ? SDL_DISABLE : SDL_ENABLE)) {
        SDL_ShowCursor(should_hide ? SDL_DISABLE : SDL_ENABLE);
    }
    if (!should_hide && d->system_cursor_hidden) {
        CGDisplayShowCursor(CGMainDisplayID());
        d->system_cursor_hidden = 0;
    } else if (should_hide && !d->system_cursor_hidden) {
        uint32_t now = SDL_GetTicks();
        if (d->cursor_retry_at && !SDL_TICKS_PASSED(now, d->cursor_retry_at)) return;
        d->system_cursor_hidden = CGDisplayHideCursor(CGMainDisplayID()) == kCGErrorSuccess;
        d->cursor_retry_at = d->system_cursor_hidden ? 0 : now + 250;
    }
}

static void tb_disp_update_windows(struct tb_display *d, int activate) {
    if (!d->is_connected) {
        tb_receiver_set_monitor_shield(0);
        SDL_SetWindowFullscreen(d->win, 0);
        SDL_HideWindow(d->win);
        if (!d->window_hidden && d->native_window) tb_receiver_window_show();
    } else if (!d->window_hidden) {
        tb_receiver_window_hide();
        SDL_ShowWindow(d->win);
        if (d->preferred_fullscreen) {
            SDL_SetWindowFullscreen(d->win, SDL_WINDOW_FULLSCREEN_DESKTOP);
        }
        tb_receiver_set_monitor_shield(d->preferred_fullscreen);
    }
    if (activate && !d->window_hidden) {
        tb_status_menu_activate();
        if (d->is_connected) SDL_RaiseWindow(d->win);
    }
    tb_disp_update_system_cursor(d);
}

static SDL_Renderer *tb_disp_try_renderer(SDL_Window *win, const char *driver) {
    if (driver && driver[0] != '\0') {
        SDL_SetHint(SDL_HINT_RENDER_DRIVER, driver);
    } else {
        SDL_SetHint(SDL_HINT_RENDER_DRIVER, "");
    }

    SDL_Renderer *ren = SDL_CreateRenderer(win, -1, SDL_RENDERER_ACCELERATED);
    if (!ren) {
        fprintf(stderr, "[disp] CreateRenderer(%s): %s\n",
                driver && driver[0] != '\0' ? driver : "default",
                SDL_GetError());
    }
    return ren;
}

static SDL_Renderer *tb_disp_create_accelerated_renderer(SDL_Window *win) {
    const char *forced_driver = getenv("TB_RECEIVER_RENDER_DRIVER");
    if (forced_driver && forced_driver[0] != '\0') {
        fprintf(stderr, "[disp] renderer override = %s\n", forced_driver);
        return tb_disp_try_renderer(win, forced_driver);
    }

#if defined(__APPLE__)
    const char *macos_drivers[] = { "opengl", "metal", NULL };
    for (int i = 0; macos_drivers[i] != NULL; i++) {
        SDL_Renderer *ren = tb_disp_try_renderer(win, macos_drivers[i]);
        if (ren) return ren;
    }
#endif

    return tb_disp_try_renderer(win, NULL);
}

struct tb_display *tb_disp_create(int fullscreen) {
    /* Best-quality scaling (linear filter; Metal backend uses bilinear
     * regardless but this sets the hint correctly). "best" enables
     * anisotropic where supported. Must be set BEFORE renderer creation. */
    SDL_SetHint(SDL_HINT_RENDER_SCALE_QUALITY, "best");
    SDL_SetHint(SDL_HINT_MAC_BACKGROUND_APP, "1");

    if (SDL_Init(SDL_INIT_VIDEO) < 0) {
        fprintf(stderr, "[disp] SDL_Init: %s\n", SDL_GetError());
        return NULL;
    }

    struct tb_display *d = (struct tb_display *)calloc(1, sizeof(*d));
    if (!d) return NULL;

    Uint32 flags = SDL_WINDOW_HIDDEN | SDL_WINDOW_ALLOW_HIGHDPI | SDL_WINDOW_RESIZABLE;

    d->win = SDL_CreateWindow(TB_PRODUCT_NAME,
                              SDL_WINDOWPOS_CENTERED, SDL_WINDOWPOS_CENTERED,
                              980, 620, flags);
    if (!d->win) {
        fprintf(stderr, "[disp] CreateWindow: %s\n", SDL_GetError());
        free(d); return NULL;
    }

    /* No VSYNC: lets us present as fast as decode produces frames.
     * On Intel iMac with Radeon Pro 570 + 5K display, VSYNC at 60Hz combined
     * with GPU→CPU NV12 transfer was stalling the pipeline to ~4 fps. */
    d->ren = tb_disp_create_accelerated_renderer(d->win);
    if (!d->ren) {
        fprintf(stderr, "[disp] CreateRenderer: %s\n", SDL_GetError());
        SDL_DestroyWindow(d->win); free(d); return NULL;
    }
    SDL_SetYUVConversionMode(SDL_YUV_CONVERSION_BT709);
    SDL_RenderSetLogicalSize(d->ren, 0, 0);

    /* report which backend SDL picked */
    SDL_RendererInfo info;
    if (SDL_GetRendererInfo(d->ren, &info) == 0) {
        fprintf(stderr, "[disp] renderer = %s\n", info.name);
    }

    int win_w = 0, win_h = 0, out_w = 0, out_h = 0;
    SDL_GetWindowSize(d->win, &win_w, &win_h);
    if (SDL_GetRendererOutputSize(d->ren, &out_w, &out_h) == 0) {
        fprintf(stderr, "[disp] window %dx%d -> drawable %dx%d\n",
                win_w, win_h, out_w, out_h);
    }

    d->preferred_fullscreen = fullscreen;
    d->native_window = strcmp(SDL_GetCurrentVideoDriver(), "cocoa") == 0;
    if (d->native_window) {
        /* AppKit can re-show the hardware cursor during a Space transition.
         * Keep its image transparent while the remote cursor is drawn. */
        Uint8 transparent[8] = {0};
        d->blank_cursor = SDL_CreateCursor(transparent, transparent, 8, 8, 0, 0);
    }
    d->is_connected = 0;
    d->cursor_x = 0;
    d->cursor_y = 0;
    d->cursor_source_w = 1;
    d->cursor_source_h = 1;
    d->cursor_visible = 0;
    d->cursor_type = 0;
    d->system_cursor_hidden = 0;
    d->cursor_dirty = 0;

    tb_status_menu_start();
    tb_disp_update_windows(d, 1);
    return d;
}

void tb_disp_destroy(struct tb_display *d) {
    if (!d) return;
    tb_receiver_set_monitor_shield(0);
    tb_receiver_window_stop();
    tb_status_menu_stop();
    if (d->system_cursor_hidden) {
        CGDisplayShowCursor(CGMainDisplayID());
        d->system_cursor_hidden = 0;
    }
    if (d->blank_cursor) {
        SDL_SetCursor(SDL_GetDefaultCursor());
        SDL_FreeCursor(d->blank_cursor);
    }
    SDL_ShowCursor(SDL_ENABLE);
    if (d->cursor_tex) SDL_DestroyTexture(d->cursor_tex);
    if (d->tex) SDL_DestroyTexture(d->tex);
    if (d->ren) SDL_DestroyRenderer(d->ren);
    if (d->win) SDL_DestroyWindow(d->win);
    SDL_EnableScreenSaver();
    SDL_Quit();
    free(d);
}

int tb_disp_ensure_texture(struct tb_display *d, int w, int h) {
    if (d->tex && d->tex_w == w && d->tex_h == h) return 0;
    if (d->tex) { SDL_DestroyTexture(d->tex); d->tex = NULL; }

    d->tex = SDL_CreateTexture(d->ren, SDL_PIXELFORMAT_NV12,
                               SDL_TEXTUREACCESS_STREAMING, w, h);
    if (!d->tex) {
        fprintf(stderr, "[disp] CreateTexture(NV12): %s\n", SDL_GetError());
        return -1;
    }
    d->tex_w = w;
    d->tex_h = h;
    fprintf(stderr, "[disp] texture %dx%d NV12\n", w, h);
    return 0;
}

static void tb_disp_draw_poly_outline(SDL_Renderer *ren, const SDL_Point *pts, int count) {
    if (!ren || !pts || count < 2) return;
    for (int i = 0; i < count; ++i) {
        const SDL_Point a = pts[i];
        const SDL_Point b = pts[(i + 1) % count];
        SDL_RenderDrawLine(ren, a.x, a.y, b.x, b.y);
    }
}

static void tb_disp_fill_poly(SDL_Renderer *ren, const SDL_Point *pts, int count) {
    if (!ren || !pts || count < 3) return;

    int min_y = pts[0].y;
    int max_y = pts[0].y;
    for (int i = 1; i < count; ++i) {
        if (pts[i].y < min_y) min_y = pts[i].y;
        if (pts[i].y > max_y) max_y = pts[i].y;
    }

    for (int y = min_y; y <= max_y; ++y) {
        int nodes[16];
        int node_count = 0;

        for (int i = 0, j = count - 1; i < count; j = i++) {
            const int yi = pts[i].y;
            const int yj = pts[j].y;
            if ((yi < y && yj >= y) || (yj < y && yi >= y)) {
                const int xi = pts[i].x;
                const int xj = pts[j].x;
                if (node_count < (int)(sizeof(nodes) / sizeof(nodes[0]))) {
                    nodes[node_count++] = xi + ((y - yi) * (xj - xi)) / (yj - yi);
                }
            }
        }

        for (int i = 1; i < node_count; ++i) {
            int v = nodes[i];
            int k = i - 1;
            while (k >= 0 && nodes[k] > v) {
                nodes[k + 1] = nodes[k];
                --k;
            }
            nodes[k + 1] = v;
        }

        for (int i = 0; i + 1 < node_count; i += 2) {
            SDL_RenderDrawLine(ren, nodes[i], y, nodes[i + 1], y);
        }
    }
}

static int tb_disp_cursor_scale(int size, int value) {
    return (size * value + 16) / 32;
}

static SDL_Point tb_disp_cursor_point(int x, int y, int size, int px, int py) {
    SDL_Point p = {
        x + tb_disp_cursor_scale(size, px),
        y + tb_disp_cursor_scale(size, py)
    };
    return p;
}

static void draw_scaled_rect(SDL_Renderer *ren, int cx, int cy, int size, int rx1, int ry1, int rx2, int ry2) {
    SDL_Rect r;
    int x1 = cx + tb_disp_cursor_scale(size, rx1);
    int y1 = cy + tb_disp_cursor_scale(size, ry1);
    int x2 = cx + tb_disp_cursor_scale(size, rx2);
    int y2 = cy + tb_disp_cursor_scale(size, ry2);
    r.x = x1 < x2 ? x1 : x2;
    r.y = y1 < y2 ? y1 : y2;
    r.w = x2 > x1 ? (x2 - x1) : (x1 - x2);
    r.h = y2 > y1 ? (y2 - y1) : (y1 - y2);
    if (r.w == 0) r.w = 1;
    if (r.h == 0) r.h = 1;
    SDL_RenderFillRect(ren, &r);
}

static void tb_disp_draw_cursor(struct tb_display *d) {
    if (!d || !d->cursor_visible || d->cursor_source_w <= 0 || d->cursor_source_h <= 0) return;

    int out_w = 0, out_h = 0;
    if (SDL_GetRendererOutputSize(d->ren, &out_w, &out_h) < 0 || out_w <= 0 || out_h <= 0) {
        return;
    }

    const double sx = (double)out_w / (double)d->cursor_source_w;
    const double sy = (double)out_h / (double)d->cursor_source_h;
    const int x = (int)((double)d->cursor_x * sx);
    const int y = (int)((double)d->cursor_y * sy);

    if (d->cursor_tex) {
        /* The image is in the sender's pixels; scale it the way the desktop
         * around it is scaled, so it keeps the size it has on the Mac. */
        const double points_per_pixel = 100.0 / (double)d->cursor_ppp_x100;
        const SDL_Rect dst = {
            x - (int)((double)d->cursor_hot_x * points_per_pixel * sx + 0.5),
            y - (int)((double)d->cursor_hot_y * points_per_pixel * sy + 0.5),
            (int)((double)d->cursor_tex_w * points_per_pixel * sx + 0.5),
            (int)((double)d->cursor_tex_h * points_per_pixel * sy + 0.5),
        };
        SDL_RenderCopy(d->ren, d->cursor_tex, NULL, &dst);
        return;
    }
    const int size = d->cursor_large
        ? (out_w >= 5000 ? 58 : 44)
        : (out_w >= 5000 ? 32 : 24);
    SDL_BlendMode old_blend = SDL_BLENDMODE_NONE;
    (void)SDL_GetRenderDrawBlendMode(d->ren, &old_blend);

    SDL_SetRenderDrawBlendMode(d->ren, SDL_BLENDMODE_BLEND);

    if (d->cursor_type == 1) {
        /* I-Beam (Text Cursor) */
        /* Draw Shadow */
        SDL_SetRenderDrawColor(d->ren, 0, 0, 0, 70);
        int sx_off = 1, sy_off = 2;
        draw_scaled_rect(d->ren, x + sx_off, y + sy_off, size, -8, -14, 8, -10);
        draw_scaled_rect(d->ren, x + sx_off, y + sy_off, size, -8, 10, 8, 14);
        draw_scaled_rect(d->ren, x + sx_off, y + sy_off, size, -2, -12, 2, 12);

        /* Draw Outline (White) */
        SDL_SetRenderDrawColor(d->ren, 255, 255, 255, 255);
        draw_scaled_rect(d->ren, x, y, size, -8, -14, 8, -10);
        draw_scaled_rect(d->ren, x, y, size, -8, 10, 8, 14);
        draw_scaled_rect(d->ren, x, y, size, -2, -12, 2, 12);

        /* Draw Body (Black) */
        SDL_SetRenderDrawColor(d->ren, 0, 0, 0, 255);
        draw_scaled_rect(d->ren, x, y, size, -7, -13, 7, -11);
        draw_scaled_rect(d->ren, x, y, size, -7, 11, 7, 13);
        draw_scaled_rect(d->ren, x, y, size, -1, -11, 1, 11);
    }
    else if (d->cursor_type == 2) {
        /* Pointing Hand */
        const int cx = x - tb_disp_cursor_scale(size, 10);
        const int cy = y;
        SDL_Point shadow[] = {
            tb_disp_cursor_point(cx + 2, cy + 3, size, 10, 0),
            tb_disp_cursor_point(cx + 2, cy + 3, size, 13, 2),
            tb_disp_cursor_point(cx + 2, cy + 3, size, 13, 11),
            tb_disp_cursor_point(cx + 2, cy + 3, size, 17, 11),
            tb_disp_cursor_point(cx + 2, cy + 3, size, 17, 15),
            tb_disp_cursor_point(cx + 2, cy + 3, size, 16, 17),
            tb_disp_cursor_point(cx + 2, cy + 3, size, 16, 20),
            tb_disp_cursor_point(cx + 2, cy + 3, size, 14, 22),
            tb_disp_cursor_point(cx + 2, cy + 3, size, 14, 24),
            tb_disp_cursor_point(cx + 2, cy + 3, size, 11, 27),
            tb_disp_cursor_point(cx + 2, cy + 3, size, 5, 27),
            tb_disp_cursor_point(cx + 2, cy + 3, size, 1, 20),
            tb_disp_cursor_point(cx + 2, cy + 3, size, 0, 16),
            tb_disp_cursor_point(cx + 2, cy + 3, size, 3, 13),
            tb_disp_cursor_point(cx + 2, cy + 3, size, 7, 11),
            tb_disp_cursor_point(cx + 2, cy + 3, size, 7, 2)
        };
        SDL_SetRenderDrawColor(d->ren, 0, 0, 0, 70);
        tb_disp_fill_poly(d->ren, shadow, (int)(sizeof(shadow) / sizeof(shadow[0])));

        SDL_Point outline[] = {
            tb_disp_cursor_point(cx, cy, size, 10, 0),
            tb_disp_cursor_point(cx, cy, size, 13, 2),
            tb_disp_cursor_point(cx, cy, size, 13, 11),
            tb_disp_cursor_point(cx, cy, size, 17, 11),
            tb_disp_cursor_point(cx, cy, size, 17, 15),
            tb_disp_cursor_point(cx, cy, size, 16, 17),
            tb_disp_cursor_point(cx, cy, size, 16, 20),
            tb_disp_cursor_point(cx, cy, size, 14, 22),
            tb_disp_cursor_point(cx, cy, size, 14, 24),
            tb_disp_cursor_point(cx, cy, size, 11, 27),
            tb_disp_cursor_point(cx, cy, size, 5, 27),
            tb_disp_cursor_point(cx, cy, size, 1, 20),
            tb_disp_cursor_point(cx, cy, size, 0, 16),
            tb_disp_cursor_point(cx, cy, size, 3, 13),
            tb_disp_cursor_point(cx, cy, size, 7, 11),
            tb_disp_cursor_point(cx, cy, size, 7, 2)
        };
        SDL_SetRenderDrawColor(d->ren, 255, 255, 255, 255);
        tb_disp_fill_poly(d->ren, outline, (int)(sizeof(outline) / sizeof(outline[0])));
        tb_disp_draw_poly_outline(d->ren, outline, (int)(sizeof(outline) / sizeof(outline[0])));

        SDL_Point body[] = {
            tb_disp_cursor_point(cx, cy, size, 10, 2),
            tb_disp_cursor_point(cx, cy, size, 12, 3),
            tb_disp_cursor_point(cx, cy, size, 12, 11),
            tb_disp_cursor_point(cx, cy, size, 15, 12),
            tb_disp_cursor_point(cx, cy, size, 15, 14),
            tb_disp_cursor_point(cx, cy, size, 14, 17),
            tb_disp_cursor_point(cx, cy, size, 14, 19),
            tb_disp_cursor_point(cx, cy, size, 12, 21),
            tb_disp_cursor_point(cx, cy, size, 12, 23),
            tb_disp_cursor_point(cx, cy, size, 10, 25),
            tb_disp_cursor_point(cx, cy, size, 6, 25),
            tb_disp_cursor_point(cx, cy, size, 3, 19),
            tb_disp_cursor_point(cx, cy, size, 2, 16),
            tb_disp_cursor_point(cx, cy, size, 4, 14),
            tb_disp_cursor_point(cx, cy, size, 8, 12),
            tb_disp_cursor_point(cx, cy, size, 8, 3)
        };
        SDL_SetRenderDrawColor(d->ren, 0, 0, 0, 255);
        tb_disp_fill_poly(d->ren, body, (int)(sizeof(body) / sizeof(body[0])));
        tb_disp_draw_poly_outline(d->ren, body, (int)(sizeof(body) / sizeof(body[0])));
    }
    else if (d->cursor_type == 3) {
        /* Resize Horizontal */
        const int cx = x - tb_disp_cursor_scale(size, 16);
        const int cy = y - tb_disp_cursor_scale(size, 16);
        SDL_Point shadow[] = {
            tb_disp_cursor_point(cx + 2, cy + 3, size, 2, 16),
            tb_disp_cursor_point(cx + 2, cy + 3, size, 8, 10),
            tb_disp_cursor_point(cx + 2, cy + 3, size, 8, 13),
            tb_disp_cursor_point(cx + 2, cy + 3, size, 24, 13),
            tb_disp_cursor_point(cx + 2, cy + 3, size, 24, 10),
            tb_disp_cursor_point(cx + 2, cy + 3, size, 30, 16),
            tb_disp_cursor_point(cx + 2, cy + 3, size, 24, 22),
            tb_disp_cursor_point(cx + 2, cy + 3, size, 24, 19),
            tb_disp_cursor_point(cx + 2, cy + 3, size, 8, 19),
            tb_disp_cursor_point(cx + 2, cy + 3, size, 8, 22)
        };
        SDL_SetRenderDrawColor(d->ren, 0, 0, 0, 70);
        tb_disp_fill_poly(d->ren, shadow, (int)(sizeof(shadow) / sizeof(shadow[0])));

        SDL_Point outline[] = {
            tb_disp_cursor_point(cx, cy, size, 2, 16),
            tb_disp_cursor_point(cx, cy, size, 8, 10),
            tb_disp_cursor_point(cx, cy, size, 8, 13),
            tb_disp_cursor_point(cx, cy, size, 24, 13),
            tb_disp_cursor_point(cx, cy, size, 24, 10),
            tb_disp_cursor_point(cx, cy, size, 30, 16),
            tb_disp_cursor_point(cx, cy, size, 24, 22),
            tb_disp_cursor_point(cx, cy, size, 24, 19),
            tb_disp_cursor_point(cx, cy, size, 8, 19),
            tb_disp_cursor_point(cx, cy, size, 8, 22)
        };
        SDL_SetRenderDrawColor(d->ren, 255, 255, 255, 255);
        tb_disp_fill_poly(d->ren, outline, (int)(sizeof(outline) / sizeof(outline[0])));
        tb_disp_draw_poly_outline(d->ren, outline, (int)(sizeof(outline) / sizeof(outline[0])));

        SDL_Point body[] = {
            tb_disp_cursor_point(cx, cy, size, 5, 16),
            tb_disp_cursor_point(cx, cy, size, 8, 12),
            tb_disp_cursor_point(cx, cy, size, 8, 15),
            tb_disp_cursor_point(cx, cy, size, 24, 15),
            tb_disp_cursor_point(cx, cy, size, 24, 12),
            tb_disp_cursor_point(cx, cy, size, 27, 16),
            tb_disp_cursor_point(cx, cy, size, 24, 20),
            tb_disp_cursor_point(cx, cy, size, 24, 17),
            tb_disp_cursor_point(cx, cy, size, 8, 17),
            tb_disp_cursor_point(cx, cy, size, 8, 20)
        };
        SDL_SetRenderDrawColor(d->ren, 0, 0, 0, 255);
        tb_disp_fill_poly(d->ren, body, (int)(sizeof(body) / sizeof(body[0])));
        tb_disp_draw_poly_outline(d->ren, body, (int)(sizeof(body) / sizeof(body[0])));
    }
    else if (d->cursor_type == 4) {
        /* Resize Vertical */
        const int cx = x - tb_disp_cursor_scale(size, 16);
        const int cy = y - tb_disp_cursor_scale(size, 16);
        SDL_Point shadow[] = {
            tb_disp_cursor_point(cx + 2, cy + 3, size, 16, 2),
            tb_disp_cursor_point(cx + 2, cy + 3, size, 22, 8),
            tb_disp_cursor_point(cx + 2, cy + 3, size, 19, 8),
            tb_disp_cursor_point(cx + 2, cy + 3, size, 19, 24),
            tb_disp_cursor_point(cx + 2, cy + 3, size, 22, 24),
            tb_disp_cursor_point(cx + 2, cy + 3, size, 16, 30),
            tb_disp_cursor_point(cx + 2, cy + 3, size, 10, 24),
            tb_disp_cursor_point(cx + 2, cy + 3, size, 13, 24),
            tb_disp_cursor_point(cx + 2, cy + 3, size, 13, 8),
            tb_disp_cursor_point(cx + 2, cy + 3, size, 10, 8)
        };
        SDL_SetRenderDrawColor(d->ren, 0, 0, 0, 70);
        tb_disp_fill_poly(d->ren, shadow, (int)(sizeof(shadow) / sizeof(shadow[0])));

        SDL_Point outline[] = {
            tb_disp_cursor_point(cx, cy, size, 16, 2),
            tb_disp_cursor_point(cx, cy, size, 22, 8),
            tb_disp_cursor_point(cx, cy, size, 19, 8),
            tb_disp_cursor_point(cx, cy, size, 19, 24),
            tb_disp_cursor_point(cx, cy, size, 22, 24),
            tb_disp_cursor_point(cx, cy, size, 16, 30),
            tb_disp_cursor_point(cx, cy, size, 10, 24),
            tb_disp_cursor_point(cx, cy, size, 13, 24),
            tb_disp_cursor_point(cx, cy, size, 13, 8),
            tb_disp_cursor_point(cx, cy, size, 10, 8)
        };
        SDL_SetRenderDrawColor(d->ren, 255, 255, 255, 255);
        tb_disp_fill_poly(d->ren, outline, (int)(sizeof(outline) / sizeof(outline[0])));
        tb_disp_draw_poly_outline(d->ren, outline, (int)(sizeof(outline) / sizeof(outline[0])));

        SDL_Point body[] = {
            tb_disp_cursor_point(cx, cy, size, 16, 5),
            tb_disp_cursor_point(cx, cy, size, 20, 8),
            tb_disp_cursor_point(cx, cy, size, 17, 8),
            tb_disp_cursor_point(cx, cy, size, 17, 24),
            tb_disp_cursor_point(cx, cy, size, 20, 24),
            tb_disp_cursor_point(cx, cy, size, 16, 27),
            tb_disp_cursor_point(cx, cy, size, 12, 24),
            tb_disp_cursor_point(cx, cy, size, 15, 24),
            tb_disp_cursor_point(cx, cy, size, 15, 8),
            tb_disp_cursor_point(cx, cy, size, 12, 8)
        };
        SDL_SetRenderDrawColor(d->ren, 0, 0, 0, 255);
        tb_disp_fill_poly(d->ren, body, (int)(sizeof(body) / sizeof(body[0])));
        tb_disp_draw_poly_outline(d->ren, body, (int)(sizeof(body) / sizeof(body[0])));
    }
    else if (d->cursor_type == 6) {
        /* Crosshair */
        /* Draw Shadow */
        SDL_SetRenderDrawColor(d->ren, 0, 0, 0, 70);
        int sx_off = 1, sy_off = 2;
        draw_scaled_rect(d->ren, x + sx_off, y + sy_off, size, -15, -2, -2, 2);
        draw_scaled_rect(d->ren, x + sx_off, y + sy_off, size, 2, -2, 15, 2);
        draw_scaled_rect(d->ren, x + sx_off, y + sy_off, size, -2, -15, 2, -2);
        draw_scaled_rect(d->ren, x + sx_off, y + sy_off, size, -2, 2, 2, 15);

        /* Draw Outline (White) */
        SDL_SetRenderDrawColor(d->ren, 255, 255, 255, 255);
        draw_scaled_rect(d->ren, x, y, size, -15, -2, -2, 2);
        draw_scaled_rect(d->ren, x, y, size, 2, -2, 15, 2);
        draw_scaled_rect(d->ren, x, y, size, -2, -15, 2, -2);
        draw_scaled_rect(d->ren, x, y, size, -2, 2, 2, 15);

        /* Draw Body (Black) */
        SDL_SetRenderDrawColor(d->ren, 0, 0, 0, 255);
        draw_scaled_rect(d->ren, x, y, size, -14, -1, -3, 1);
        draw_scaled_rect(d->ren, x, y, size, 3, -1, 14, 1);
        draw_scaled_rect(d->ren, x, y, size, -1, -14, 1, -3);
        draw_scaled_rect(d->ren, x, y, size, -1, 3, 1, 14);
    }
    else if (d->cursor_type == 7) {
        /* Northwest-Southeast diagonal resize cursor (NWSE) */
        const int cx = x - tb_disp_cursor_scale(size, 16);
        const int cy = y - tb_disp_cursor_scale(size, 16);
        SDL_Point shadow[] = {
            tb_disp_cursor_point(cx + 2, cy + 3, size, 4, 4),
            tb_disp_cursor_point(cx + 2, cy + 3, size, 12, 4),
            tb_disp_cursor_point(cx + 2, cy + 3, size, 10, 7),
            tb_disp_cursor_point(cx + 2, cy + 3, size, 22, 19),
            tb_disp_cursor_point(cx + 2, cy + 3, size, 28, 20),
            tb_disp_cursor_point(cx + 2, cy + 3, size, 28, 28),
            tb_disp_cursor_point(cx + 2, cy + 3, size, 20, 28),
            tb_disp_cursor_point(cx + 2, cy + 3, size, 22, 25),
            tb_disp_cursor_point(cx + 2, cy + 3, size, 10, 13),
            tb_disp_cursor_point(cx + 2, cy + 3, size, 4, 12)
        };
        SDL_SetRenderDrawColor(d->ren, 0, 0, 0, 70);
        tb_disp_fill_poly(d->ren, shadow, (int)(sizeof(shadow) / sizeof(shadow[0])));

        SDL_Point outline[] = {
            tb_disp_cursor_point(cx, cy, size, 4, 4),
            tb_disp_cursor_point(cx, cy, size, 12, 4),
            tb_disp_cursor_point(cx, cy, size, 10, 7),
            tb_disp_cursor_point(cx, cy, size, 22, 19),
            tb_disp_cursor_point(cx, cy, size, 28, 20),
            tb_disp_cursor_point(cx, cy, size, 28, 28),
            tb_disp_cursor_point(cx, cy, size, 20, 28),
            tb_disp_cursor_point(cx, cy, size, 22, 25),
            tb_disp_cursor_point(cx, cy, size, 10, 13),
            tb_disp_cursor_point(cx, cy, size, 4, 12)
        };
        SDL_SetRenderDrawColor(d->ren, 255, 255, 255, 255);
        tb_disp_fill_poly(d->ren, outline, (int)(sizeof(outline) / sizeof(outline[0])));
        tb_disp_draw_poly_outline(d->ren, outline, (int)(sizeof(outline) / sizeof(outline[0])));

        SDL_Point body[] = {
            tb_disp_cursor_point(cx, cy, size, 7, 7),
            tb_disp_cursor_point(cx, cy, size, 12, 7),
            tb_disp_cursor_point(cx, cy, size, 10, 9),
            tb_disp_cursor_point(cx, cy, size, 21, 20),
            tb_disp_cursor_point(cx, cy, size, 25, 20),
            tb_disp_cursor_point(cx, cy, size, 25, 25),
            tb_disp_cursor_point(cx, cy, size, 20, 25),
            tb_disp_cursor_point(cx, cy, size, 22, 23),
            tb_disp_cursor_point(cx, cy, size, 11, 12),
            tb_disp_cursor_point(cx, cy, size, 7, 12)
        };
        SDL_SetRenderDrawColor(d->ren, 0, 0, 0, 255);
        tb_disp_fill_poly(d->ren, body, (int)(sizeof(body) / sizeof(body[0])));
        tb_disp_draw_poly_outline(d->ren, body, (int)(sizeof(body) / sizeof(body[0])));
    }
    else if (d->cursor_type == 8) {
        /* Northeast-Southwest diagonal resize cursor (NESW) */
        const int cx = x - tb_disp_cursor_scale(size, 16);
        const int cy = y - tb_disp_cursor_scale(size, 16);
        SDL_Point shadow[] = {
            tb_disp_cursor_point(cx + 2, cy + 3, size, 28, 4),
            tb_disp_cursor_point(cx + 2, cy + 3, size, 20, 4),
            tb_disp_cursor_point(cx + 2, cy + 3, size, 22, 7),
            tb_disp_cursor_point(cx + 2, cy + 3, size, 10, 19),
            tb_disp_cursor_point(cx + 2, cy + 3, size, 4, 20),
            tb_disp_cursor_point(cx + 2, cy + 3, size, 4, 28),
            tb_disp_cursor_point(cx + 2, cy + 3, size, 12, 28),
            tb_disp_cursor_point(cx + 2, cy + 3, size, 10, 25),
            tb_disp_cursor_point(cx + 2, cy + 3, size, 22, 13),
            tb_disp_cursor_point(cx + 2, cy + 3, size, 28, 12)
        };
        SDL_SetRenderDrawColor(d->ren, 0, 0, 0, 70);
        tb_disp_fill_poly(d->ren, shadow, (int)(sizeof(shadow) / sizeof(shadow[0])));

        SDL_Point outline[] = {
            tb_disp_cursor_point(cx, cy, size, 28, 4),
            tb_disp_cursor_point(cx, cy, size, 20, 4),
            tb_disp_cursor_point(cx, cy, size, 22, 7),
            tb_disp_cursor_point(cx, cy, size, 10, 19),
            tb_disp_cursor_point(cx, cy, size, 4, 20),
            tb_disp_cursor_point(cx, cy, size, 4, 28),
            tb_disp_cursor_point(cx, cy, size, 12, 28),
            tb_disp_cursor_point(cx, cy, size, 10, 25),
            tb_disp_cursor_point(cx, cy, size, 22, 13),
            tb_disp_cursor_point(cx, cy, size, 28, 12)
        };
        SDL_SetRenderDrawColor(d->ren, 255, 255, 255, 255);
        tb_disp_fill_poly(d->ren, outline, (int)(sizeof(outline) / sizeof(outline[0])));
        tb_disp_draw_poly_outline(d->ren, outline, (int)(sizeof(outline) / sizeof(outline[0])));

        SDL_Point body[] = {
            tb_disp_cursor_point(cx, cy, size, 25, 7),
            tb_disp_cursor_point(cx, cy, size, 20, 7),
            tb_disp_cursor_point(cx, cy, size, 22, 9),
            tb_disp_cursor_point(cx, cy, size, 11, 20),
            tb_disp_cursor_point(cx, cy, size, 7, 20),
            tb_disp_cursor_point(cx, cy, size, 7, 25),
            tb_disp_cursor_point(cx, cy, size, 12, 25),
            tb_disp_cursor_point(cx, cy, size, 10, 23),
            tb_disp_cursor_point(cx, cy, size, 21, 12),
            tb_disp_cursor_point(cx, cy, size, 25, 12)
        };
        SDL_SetRenderDrawColor(d->ren, 0, 0, 0, 255);
        tb_disp_fill_poly(d->ren, body, (int)(sizeof(body) / sizeof(body[0])));
        tb_disp_draw_poly_outline(d->ren, body, (int)(sizeof(body) / sizeof(body[0])));
    }
    else {
        /* Default: Arrow (Type 0, 5, or fallback) */
        SDL_Point shadow[] = {
            tb_disp_cursor_point(x + 2, y + 3, size, 0, 0),
            tb_disp_cursor_point(x + 2, y + 3, size, 0, 33),
            tb_disp_cursor_point(x + 2, y + 3, size, 7, 25),
            tb_disp_cursor_point(x + 2, y + 3, size, 13, 38),
            tb_disp_cursor_point(x + 2, y + 3, size, 20, 35),
            tb_disp_cursor_point(x + 2, y + 3, size, 14, 22),
            tb_disp_cursor_point(x + 2, y + 3, size, 24, 22)
        };
        SDL_SetRenderDrawColor(d->ren, 0, 0, 0, 70);
        tb_disp_fill_poly(d->ren, shadow, (int)(sizeof(shadow) / sizeof(shadow[0])));

        SDL_Point outline[] = {
            tb_disp_cursor_point(x, y, size, 0, 0),
            tb_disp_cursor_point(x, y, size, 0, 33),
            tb_disp_cursor_point(x, y, size, 7, 25),
            tb_disp_cursor_point(x, y, size, 13, 38),
            tb_disp_cursor_point(x, y, size, 20, 35),
            tb_disp_cursor_point(x, y, size, 14, 22),
            tb_disp_cursor_point(x, y, size, 24, 22)
        };
        SDL_SetRenderDrawColor(d->ren, 255, 255, 255, 255);
        tb_disp_fill_poly(d->ren, outline, (int)(sizeof(outline) / sizeof(outline[0])));
        tb_disp_draw_poly_outline(d->ren, outline, (int)(sizeof(outline) / sizeof(outline[0])));

        SDL_Point body[] = {
            tb_disp_cursor_point(x, y, size, 3, 5),
            tb_disp_cursor_point(x, y, size, 3, 27),
            tb_disp_cursor_point(x, y, size, 8, 21),
            tb_disp_cursor_point(x, y, size, 14, 34),
            tb_disp_cursor_point(x, y, size, 16, 33),
            tb_disp_cursor_point(x, y, size, 11, 20),
            tb_disp_cursor_point(x, y, size, 19, 20)
        };
        SDL_SetRenderDrawColor(d->ren, 0, 0, 0, 255);
        tb_disp_fill_poly(d->ren, body, (int)(sizeof(body) / sizeof(body[0])));
        tb_disp_draw_poly_outline(d->ren, body, (int)(sizeof(body) / sizeof(body[0])));
    }

    SDL_SetRenderDrawBlendMode(d->ren, old_blend);
}

static void tb_disp_render_current(struct tb_display *d) {
    if (!d || !d->tex) return;
    SDL_RenderClear(d->ren);
    SDL_RenderCopy(d->ren, d->tex, NULL, NULL);
    tb_disp_draw_cursor(d);
    SDL_RenderPresent(d->ren);
    d->cursor_dirty = 0;
}

int tb_disp_render_nv12(struct tb_display *d,
                         const uint8_t *y, int y_stride,
                         const uint8_t *uv, int uv_stride,
                         int w, int h) {
    if (tb_disp_ensure_texture(d, w, h) < 0) return 0;
    if (SDL_UpdateNVTexture(d->tex, NULL,
                            y,  y_stride,
                            uv, uv_stride) < 0) {
        fprintf(stderr, "[disp] UpdateNVTexture: %s\n", SDL_GetError());
        return 0;
    }
    tb_disp_set_connection_state(d, 1);
    tb_disp_render_current(d);
    return 1;
}

void tb_disp_set_cursor(struct tb_display *d,
                        int x, int y,
                        int source_w, int source_h,
                        int visible,
                        int type,
                        int large) {
    if (!d) return;
    d->cursor_x = x;
    d->cursor_y = y;
    d->cursor_source_w = source_w > 0 ? source_w : 1;
    d->cursor_source_h = source_h > 0 ? source_h : 1;
    d->cursor_visible = visible;
    d->cursor_type = type;
    d->cursor_large = large;

    d->cursor_dirty = 1;
}

void tb_disp_set_cursor_image(struct tb_display *d,
                              const uint8_t *rgba,
                              int w, int h,
                              int hot_x, int hot_y,
                              int pixels_per_point_x100) {
    if (!d || !d->ren) return;
    if (!rgba || w <= 0 || h <= 0 || pixels_per_point_x100 <= 0) {
        if (d->cursor_tex) SDL_DestroyTexture(d->cursor_tex);
        d->cursor_tex = NULL;
        d->cursor_dirty = 1;
        return;
    }
    if (!d->cursor_tex || d->cursor_tex_w != w || d->cursor_tex_h != h) {
        if (d->cursor_tex) SDL_DestroyTexture(d->cursor_tex);
        d->cursor_tex = SDL_CreateTexture(d->ren, SDL_PIXELFORMAT_RGBA32,
                                          SDL_TEXTUREACCESS_STATIC, w, h);
        if (!d->cursor_tex) {
            fprintf(stderr, "[disp] CreateTexture(cursor): %s\n", SDL_GetError());
            return;
        }
        SDL_SetTextureBlendMode(d->cursor_tex, SDL_BLENDMODE_BLEND);
        d->cursor_tex_w = w;
        d->cursor_tex_h = h;
    }
    SDL_UpdateTexture(d->cursor_tex, NULL, rgba, w * 4);
    d->cursor_hot_x = hot_x;
    d->cursor_hot_y = hot_y;
    d->cursor_ppp_x100 = pixels_per_point_x100;
    d->cursor_dirty = 1;
}

int tb_disp_present_cursor(struct tb_display *d) {
    if (d && d->cursor_dirty && d->is_connected && d->tex) {
        tb_disp_render_current(d);
        return 1;
    }
    return 0;
}

unsigned int tb_disp_poll_actions(struct tb_display *d) {
    unsigned int actions = TB_DISP_ACTION_NONE;
    SDL_Event ev;
    while (SDL_PollEvent(&ev)) {
        if (ev.type == SDL_QUIT) d->quit = 1;
        else if (ev.type == SDL_WINDOWEVENT &&
                 (ev.window.event == SDL_WINDOWEVENT_EXPOSED ||
                  ev.window.event == SDL_WINDOWEVENT_SIZE_CHANGED ||
                  ev.window.event == SDL_WINDOWEVENT_RESTORED)) {
            d->cursor_dirty = 1;
        }
        else if (d->keyboard_capture_active && ev.type == SDL_WINDOWEVENT &&
                 ev.window.event == SDL_WINDOWEVENT_FOCUS_LOST &&
                 ev.window.windowID == SDL_GetWindowID(d->win)) {
            const struct tb_input_event reset = { .kind = TB_INPUT_EVENT_DEACTIVATE_CONTROL };
            tb_disp_queue_input_event(d, &reset);
        }
        else if (d->keyboard_capture_active && (ev.type == SDL_KEYDOWN || ev.type == SDL_KEYUP)) {
            if (ev.key.windowID != SDL_GetWindowID(d->win) || !tb_disp_window_on_active_space(d)) continue;
            const uint16_t key = tb_disp_mac_keycode_for_sdl_scancode(ev.key.keysym.scancode);
            if (key == 0xFFFF) continue;
            const SDL_Keymod mod = ev.key.keysym.mod;
            const struct tb_input_event input = {
                .kind = ev.type == SDL_KEYDOWN ? TB_INPUT_EVENT_KEY_DOWN : TB_INPUT_EVENT_KEY_UP,
                .key_code = key,
                .key_repeat = ev.key.repeat,
                .key_modifiers = ((mod & KMOD_SHIFT) ? 1 : 0) |
                                 ((mod & KMOD_CTRL) ? 2 : 0) |
                                 ((mod & KMOD_ALT) ? 4 : 0) |
                                 ((mod & KMOD_GUI) ? 8 : 0) |
                                 ((mod & KMOD_CAPS) ? 16 : 0),
            };
            tb_disp_queue_input_event(d, &input);
        }
        else if (!d->input_capture_active &&
                 !d->input_intercept_active &&
                 ev.type == SDL_KEYDOWN &&
                 ev.key.keysym.sym == SDLK_ESCAPE) d->quit = 1;
        else if (!d->input_capture_active &&
                 !d->input_intercept_active &&
                 ev.type == SDL_KEYDOWN &&
                 ev.key.keysym.sym == SDLK_l) actions |= TB_DISP_ACTION_CYCLE_LANGUAGE;
        else if (d->input_capture_active) {
            struct tb_input_event input_event;
            memset(&input_event, 0, sizeof(input_event));
            switch (ev.type) {
            case SDL_MOUSEMOTION:
                if (ev.motion.x <= 2 && ev.motion.xrel < 0 && SDL_GetTicks() - d->last_target_switch_tick > 450) {
                    input_event.kind = TB_INPUT_EVENT_SWITCH_PREV_TARGET;
                    tb_disp_queue_input_event(d, &input_event);
                    d->last_target_switch_tick = SDL_GetTicks();
                    break;
                }
                int window_width = 0;
                SDL_GetWindowSize(d->win, &window_width, NULL);
                if (ev.motion.x >= window_width - 2 && ev.motion.xrel > 0 && SDL_GetTicks() - d->last_target_switch_tick > 450) {
                    input_event.kind = TB_INPUT_EVENT_SWITCH_NEXT_TARGET;
                    tb_disp_queue_input_event(d, &input_event);
                    d->last_target_switch_tick = SDL_GetTicks();
                    break;
                }
                if (ev.motion.state & SDL_BUTTON_LMASK) input_event.kind = TB_INPUT_EVENT_LEFT_DRAG;
                else if (ev.motion.state & SDL_BUTTON_RMASK) input_event.kind = TB_INPUT_EVENT_RIGHT_DRAG;
                else if (ev.motion.state & SDL_BUTTON_MMASK) input_event.kind = TB_INPUT_EVENT_OTHER_DRAG;
                else input_event.kind = TB_INPUT_EVENT_MOVE;
                input_event.dx = ev.motion.xrel;
                input_event.dy = ev.motion.yrel;
                tb_disp_queue_input_event(d, &input_event);
                break;
            case SDL_MOUSEWHEEL:
            {
                uint32_t now = SDL_GetTicks();
                SDL_Keymod mods = SDL_GetModState();
                if ((mods & KMOD_ALT) &&
                    abs(ev.wheel.x) > abs(ev.wheel.y) &&
                    ev.wheel.x != 0 &&
                    now - d->last_space_switch_tick > 300) {
                    input_event.kind = ev.wheel.x > 0 ? TB_INPUT_EVENT_SWITCH_NEXT_SPACE : TB_INPUT_EVENT_SWITCH_PREV_SPACE;
                    tb_disp_queue_input_event(d, &input_event);
                    d->last_space_switch_tick = now;
                    d->space_gesture_accum_x = 0;
                    break;
                }
                if (abs(ev.wheel.x) > abs(ev.wheel.y) * 2 && ev.wheel.x != 0) {
                    if (now - d->last_space_gesture_tick > 250) {
                        d->space_gesture_accum_x = 0;
                    }
                    d->last_space_gesture_tick = now;
                    d->space_gesture_accum_x += ev.wheel.x;
                    if (abs(d->space_gesture_accum_x) >= 6 &&
                        now - d->last_space_switch_tick > 450) {
                        input_event.kind = d->space_gesture_accum_x > 0 ? TB_INPUT_EVENT_SWITCH_NEXT_SPACE : TB_INPUT_EVENT_SWITCH_PREV_SPACE;
                        tb_disp_queue_input_event(d, &input_event);
                        d->last_space_switch_tick = now;
                        d->space_gesture_accum_x = 0;
                    }
                    break;
                }
                if (now - d->last_space_gesture_tick > 250) {
                    d->space_gesture_accum_x = 0;
                }
                input_event.kind = TB_INPUT_EVENT_SCROLL;
                input_event.scroll_x = ev.wheel.x;
                input_event.scroll_y = ev.wheel.y;
                tb_disp_queue_input_event(d, &input_event);
                break;
            }
            case SDL_MOUSEBUTTONDOWN:
                if (ev.button.button == SDL_BUTTON_LEFT) input_event.kind = TB_INPUT_EVENT_LEFT_DOWN;
                else if (ev.button.button == SDL_BUTTON_RIGHT) input_event.kind = TB_INPUT_EVENT_RIGHT_DOWN;
                else input_event.kind = TB_INPUT_EVENT_OTHER_DOWN;
                input_event.click_count = ev.button.clicks;
                tb_disp_queue_input_event(d, &input_event);
                break;
            case SDL_MOUSEBUTTONUP:
                if (ev.button.button == SDL_BUTTON_LEFT) input_event.kind = TB_INPUT_EVENT_LEFT_UP;
                else if (ev.button.button == SDL_BUTTON_RIGHT) input_event.kind = TB_INPUT_EVENT_RIGHT_UP;
                else input_event.kind = TB_INPUT_EVENT_OTHER_UP;
                input_event.click_count = ev.button.clicks;
                tb_disp_queue_input_event(d, &input_event);
                break;
            case SDL_KEYDOWN:
                if (!ev.key.repeat) {
                    if ((ev.key.keysym.mod & KMOD_CTRL) &&
                        (ev.key.keysym.mod & KMOD_ALT) &&
                        (ev.key.keysym.mod & KMOD_GUI) &&
                        ev.key.keysym.sym == SDLK_k) {
                        input_event.kind = TB_INPUT_EVENT_DEACTIVATE_CONTROL;
                        tb_disp_queue_input_event(d, &input_event);
                        break;
                    }
                    if ((ev.key.keysym.mod & KMOD_CTRL) && (ev.key.keysym.mod & KMOD_GUI)) {
                        if (ev.key.keysym.sym == SDLK_LEFT) {
                            input_event.kind = TB_INPUT_EVENT_SWITCH_PREV_TARGET;
                            tb_disp_queue_input_event(d, &input_event);
                            break;
                        }
                        if (ev.key.keysym.sym == SDLK_RIGHT) {
                            input_event.kind = TB_INPUT_EVENT_SWITCH_NEXT_TARGET;
                            tb_disp_queue_input_event(d, &input_event);
                            break;
                        }
                    }
                    uint16_t mac_key_code = tb_disp_mac_keycode_for_sdl_scancode(ev.key.keysym.scancode);
                    if (mac_key_code == 0xFFFF) break;
                    input_event.kind = TB_INPUT_EVENT_KEY_DOWN;
                    input_event.key_code = mac_key_code;
                    tb_disp_queue_input_event(d, &input_event);
                }
                break;
            case SDL_KEYUP:
                {
                if ((ev.key.keysym.mod & KMOD_CTRL) &&
                    (ev.key.keysym.mod & KMOD_ALT) &&
                    (ev.key.keysym.mod & KMOD_GUI) &&
                    ev.key.keysym.sym == SDLK_k) {
                    break;
                }
                if ((ev.key.keysym.mod & KMOD_CTRL) && (ev.key.keysym.mod & KMOD_GUI) &&
                    (ev.key.keysym.sym == SDLK_LEFT || ev.key.keysym.sym == SDLK_RIGHT)) {
                    break;
                }
                uint16_t mac_key_code = tb_disp_mac_keycode_for_sdl_scancode(ev.key.keysym.scancode);
                if (mac_key_code == 0xFFFF) break;
                input_event.kind = TB_INPUT_EVENT_KEY_UP;
                input_event.key_code = mac_key_code;
                tb_disp_queue_input_event(d, &input_event);
                }
                break;
            default:
                break;
            }
        }
    }
    switch (tb_status_menu_action()) {
        case TB_STATUS_SHOW:
            d->window_hidden = 0;
            tb_disp_update_windows(d, 1);
            d->cursor_dirty = 1;
            break;
        case TB_STATUS_HIDE:
            d->window_hidden = 1;
            tb_receiver_set_monitor_shield(0);
            tb_receiver_window_hide();
            SDL_HideWindow(d->win);
            tb_status_menu_set_visible(0);
            break;
        case TB_STATUS_QUIT:
            d->quit = 1;
            break;
        case TB_STATUS_CYCLE_LANGUAGE:
            actions |= TB_DISP_ACTION_CYCLE_LANGUAGE;
            break;
        case TB_STATUS_NONE:
            break;
    }
    tb_disp_update_system_cursor(d);
    if (d->quit) actions |= TB_DISP_ACTION_QUIT;
    return actions;
}

int tb_disp_pop_input_event(struct tb_display *d, struct tb_input_event *out) {
    if (!d || !out) return 0;
    return tb_input_queue_pop(&d->input_queue, out);
}

int tb_disp_get_info(struct tb_display *d, struct tb_display_info *info) {
    if (!d || !info || !d->win || !d->ren) return -1;

    memset(info, 0, sizeof(*info));

    int display_index = SDL_GetWindowDisplayIndex(d->win);
    if (display_index < 0) display_index = 0;

    SDL_DisplayMode mode;
    if (SDL_GetCurrentDisplayMode(display_index, &mode) == 0) {
        info->logical_w = (uint32_t)mode.w;
        info->logical_h = (uint32_t)mode.h;
        info->active_w = info->logical_w;
        info->active_h = info->logical_h;
    }

    int window_w = 0, window_h = 0;
    int drawable_w = 0, drawable_h = 0;
    SDL_GetWindowSize(d->win, &window_w, &window_h);
    if (SDL_GetRendererOutputSize(d->ren, &drawable_w, &drawable_h) == 0) {
        info->drawable_w = (uint32_t)drawable_w;
        info->drawable_h = (uint32_t)drawable_h;
    }

    /* SDL reports a logical desktop mode on Retina displays. Query the
     * receiver window's NSScreen for native pixels instead of using its
     * transient drawable, which is only window-sized before fullscreen. */
    uint32_t native_w = 0, native_h = 0;
    if (tb_receiver_content_display_pixels(&native_w, &native_h) == 0) {
        info->active_w = native_w;
        info->active_h = native_h;
    } else {
        if (info->drawable_w > info->active_w) info->active_w = info->drawable_w;
        if (info->drawable_h > info->active_h) info->active_h = info->drawable_h;
    }

    info->window_w = (uint32_t)window_w;
    info->window_h = (uint32_t)window_h;

    const char *name = SDL_GetDisplayName(display_index);
    if (!name) name = "Receiver Display";
    snprintf(info->name, sizeof(info->name), "%s", name);
    return 0;
}

void tb_disp_set_connection_state(struct tb_display *d, int connected) {
    if (!d || d->is_connected == connected) return;
    d->is_connected = connected;
    if (!connected && d->tex) {
        SDL_DestroyTexture(d->tex);
        d->tex = NULL;
    }
    tb_disp_update_windows(d, connected);
}

void tb_disp_set_input_capture_active(struct tb_display *d, int active) {
    if (!d) return;
    d->input_capture_active = active ? 1 : 0;
    tb_disp_update_system_cursor(d);
}

void tb_disp_set_keyboard_capture_active(struct tb_display *d, int active) {
    if (!d || d->keyboard_capture_active == active) return;
    d->keyboard_capture_active = active;
    memset(&d->input_queue, 0, sizeof(d->input_queue));
}

void tb_disp_set_input_intercept_active(struct tb_display *d, int active) {
    if (!d) return;
    d->input_intercept_active = active ? 1 : 0;
    tb_disp_update_system_cursor(d);
}

int tb_disp_window_on_active_space(struct tb_display *d) {
    /* Whether the receiver's display window is on the Space the user is
     * currently viewing. The receiverMaster global event tap fires for events
     * on every Space, but the user only intends to drive the sender while
     * looking at this (fullscreen) window. When they switch to another Space on
     * the receiver, this window is no longer on the active Space and the caller
     * stops forwarding so local work doesn't leak to the sender's cursor.
     *
     * Keyboard focus is not a reliable signal here: a fullscreen window can stay
     * key across a Space switch when the receiver app remains active on the new
     * (empty) Space. -[NSWindow isOnActiveSpace] is a direct, purely spatial
     * query to the window server, so it stays correct in that case. */
    if (!d || !d->win || d->window_hidden) return 0;
    return tb_window_on_active_space(d->win);
}

void tb_disp_render_status(struct tb_display *d,
                           const char *ip,
                           const char *status,
                           const char *sender,
                           const char *panel,
                           const char *mode,
                           const char *language,
                           const char *permissions,
                           int connecting) {
    if (!d || d->is_connected || !d->native_window) return;
    tb_receiver_window_update(ip, status, sender, panel, mode, language, permissions, connecting);
}

void tb_disp_set_brightness(struct tb_display *d, double level) {
    (void)d;
    if (level < 0.0) level = 0.0;
    if (level > 1.0) level = 1.0;

    void *lib = dlopen("/System/Library/PrivateFrameworks/DisplayServices.framework/Versions/A/DisplayServices", RTLD_LAZY);
    if (!lib) {
        fprintf(stderr, "[disp] failed to dlopen DisplayServices\n");
        return;
    }

    typedef int (*SetBrightnessFunc)(CGDirectDisplayID display, float brightness);
    SetBrightnessFunc set_brightness = (SetBrightnessFunc)dlsym(lib, "DisplayServicesSetBrightness");
    if (!set_brightness) {
        fprintf(stderr, "[disp] failed to find DisplayServicesSetBrightness symbol\n");
        dlclose(lib);
        return;
    }

    CGDirectDisplayID displays[16];
    uint32_t count = 0;
    if (CGGetActiveDisplayList(16, displays, &count) == kCGErrorSuccess) {
        for (uint32_t i = 0; i < count; i++) {
            set_brightness(displays[i], (float)level);
        }
    } else {
        set_brightness(CGMainDisplayID(), (float)level);
    }

    dlclose(lib);
}
