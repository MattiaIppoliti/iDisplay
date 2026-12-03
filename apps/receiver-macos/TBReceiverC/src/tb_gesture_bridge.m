#import "tb_gesture_bridge.h"

#import <AppKit/AppKit.h>
#import <CoreGraphics/CoreGraphics.h>
#include <stdio.h>

static NSWindow *tb_receiver_content_window(void) {
    NSWindow *content = nil;
    CGFloat best_area = 0.0;
    for (NSWindow *window in NSApp.windows) {
        if (!window.isVisible) continue;
        NSSize size = window.frame.size;
        CGFloat area = size.width * size.height;
        if (area < 200.0 * 200.0) continue;
        if (area > best_area) {
            best_area = area;
            content = window;
        }
    }
    return content;
}

int tb_receiver_content_display_pixels(uint32_t *width, uint32_t *height) {
    if (!width || !height) return -1;
    *width = 0;
    *height = 0;

    @autoreleasepool {
        NSWindow *content = tb_receiver_content_window();
        NSScreen *screen = content.screen ?: NSScreen.mainScreen;
        NSNumber *screen_number = screen.deviceDescription[@"NSScreenNumber"];
        if (!screen_number) return -1;

        CGDirectDisplayID display = (CGDirectDisplayID)screen_number.unsignedIntValue;
        CGDisplayModeRef mode = CGDisplayCopyDisplayMode(display);
        const size_t pixels_w = mode
            ? CGDisplayModeGetPixelWidth(mode)
            : CGDisplayPixelsWide(display);
        const size_t pixels_h = mode
            ? CGDisplayModeGetPixelHeight(mode)
            : CGDisplayPixelsHigh(display);
        if (mode) CFRelease(mode);
        if (!pixels_w || !pixels_h) return -1;

        *width = (uint32_t)pixels_w;
        *height = (uint32_t)pixels_h;
        return 0;
    }
}

static BOOL g_monitor_shield_active = NO;
static uint64_t g_monitor_shield_generation = 0;
static NSMutableArray *g_monitor_shield_observers = nil;

static NSWindowLevel tb_monitor_shield_level(void) {
    NSWindowLevel status_level =
        (NSWindowLevel)CGWindowLevelForKey(kCGStatusWindowLevelKey);
    NSWindowLevel popup_level =
        (NSWindowLevel)CGWindowLevelForKey(kCGPopUpMenuWindowLevelKey);

    /* Notification Center banners use the status-window level. A banner that
     * arrives after the Receiver can therefore cover it when both windows
     * share that level. Use the first free level above status windows, while
     * deliberately staying below pop-up menus and the screen saver/lock UI. */
    return status_level + 1 < popup_level ? status_level + 1 : status_level;
}

static void tb_apply_monitor_shield(void) {
    NSWindow *content = tb_receiver_content_window();
    if (!content) return;

    /* Keep local banners and the menu bar behind the active monitor surface
     * without using invasive private or screen-saver window levels. */
    NSWindowLevel desired = g_monitor_shield_active
        ? tb_monitor_shield_level()
        : NSNormalWindowLevel;
    BOOL level_changed = content.level != desired;
    if (level_changed) {
        content.level = desired;
    }
    if (g_monitor_shield_active && level_changed) {
        /* Do not make the Receiver key, but keep it first within its level if
         * macOS or SDL has reordered windows during a fullscreen transition. */
        [content orderFrontRegardless];
    }
}

static void tb_schedule_monitor_shield_reapply(uint64_t generation,
                                               int64_t delay_ms) {
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, delay_ms * NSEC_PER_MSEC),
                   dispatch_get_main_queue(), ^{
        if (g_monitor_shield_active &&
            generation == g_monitor_shield_generation) {
            tb_apply_monitor_shield();
        }
    });
}

static void tb_install_monitor_shield_observers(void) {
    if (g_monitor_shield_observers) return;

    NSNotificationCenter *center = NSNotificationCenter.defaultCenter;
    NSArray<NSNotificationName> *names = @[
        NSWindowDidEnterFullScreenNotification,
        NSWindowDidExitFullScreenNotification,
        NSWindowDidChangeScreenNotification,
        NSWindowDidChangeBackingPropertiesNotification,
        NSApplicationDidChangeScreenParametersNotification,
    ];
    g_monitor_shield_observers = [NSMutableArray arrayWithCapacity:names.count];

    for (NSNotificationName name in names) {
        id token = [center addObserverForName:name
                                       object:nil
                                        queue:NSOperationQueue.mainQueue
                                   usingBlock:^(NSNotification *notification) {
            if (!g_monitor_shield_active) return;

            id object = notification.object;
            if ([object isKindOfClass:NSWindow.class] &&
                object != tb_receiver_content_window()) {
                return;
            }

            /* Apply after AppKit finishes dispatching the transition event,
             * then once more after its final window-server reconciliation. */
            uint64_t generation = g_monitor_shield_generation;
            tb_schedule_monitor_shield_reapply(generation, 0);
            tb_schedule_monitor_shield_reapply(generation, 250);
        }];
        [g_monitor_shield_observers addObject:token];
    }
}

static void tb_remove_monitor_shield_observers(void) {
    if (!g_monitor_shield_observers) return;
    NSNotificationCenter *center = NSNotificationCenter.defaultCenter;
    for (id token in g_monitor_shield_observers) {
        [center removeObserver:token];
    }
    g_monitor_shield_observers = nil;
}

void tb_receiver_set_monitor_shield(int active) {
    @autoreleasepool {
        BOOL normalized = active ? YES : NO;
        BOOL changed = normalized != g_monitor_shield_active;
        // Repeated input-state refreshes must not invalidate pending retries.
        if (!changed) {
            tb_apply_monitor_shield();
            return;
        }
        g_monitor_shield_active = normalized;
        uint64_t generation = ++g_monitor_shield_generation;
        if (normalized) {
            tb_install_monitor_shield_observers();
        } else {
            tb_remove_monitor_shield_observers();
        }
        tb_apply_monitor_shield();

        /* SDL can return before AppKit and the window server finish the Space
         * transition. Use bounded retries; no polling remains after 2.5 s. */
        if (normalized) {
            tb_schedule_monitor_shield_reapply(generation, 250);
            tb_schedule_monitor_shield_reapply(generation, 1000);
            tb_schedule_monitor_shield_reapply(generation, 2500);
        }

        if (changed) {
            fprintf(stderr,
                    "[display] monitor shield=%d level=%ld\n",
                    normalized ? 1 : 0,
                    (long)(normalized
                        ? tb_monitor_shield_level()
                        : NSNormalWindowLevel));
        }
    }
}

int tb_window_on_active_space(void) {
    /* Whether the receiver's content window is on the Space the user is
     * currently viewing. Used to gate receiverMaster forwarding so local work
     * on another (receiver-only) Space doesn't move the sender's cursor.
     *
     * We deliberately avoid SDL_GetWindowWMInfo here: it is version-gated and
     * fails when the app is compiled against newer SDL headers than the bundled
     * runtime (as happens on the Intel build), which would silently fail open.
     * Instead we find our largest visible window via NSApp and query the window
     * server directly with -[NSWindow isOnActiveSpace]. That is purely spatial,
     * so — unlike keyboard focus — it stays correct even when the receiver app
     * remains the active application on another Space. */
    NSWindow *content = tb_receiver_content_window();
    CGFloat best_area = content ? content.frame.size.width * content.frame.size.height : 0.0;
    NSArray<NSWindow *> *windows = NSApp.windows;

    /* Fail open (forward) only when we genuinely can't find a content window. */
    int on_active = content ? (content.isOnActiveSpace ? 1 : 0) : 1;

    /* Log on decision flips only, to keep the input hot path quiet. */
    static int last = -1;
    if (on_active != last) {
        last = on_active;
        fprintf(stderr,
                "[input] forward-gate on_active_space=%d (window=%s area=%.0f "
                "collectionBehavior=0x%lx windows=%lu)\n",
                on_active, content ? "found" : "none", best_area,
                content ? (unsigned long)content.collectionBehavior : 0UL,
                (unsigned long)windows.count);
    }
    return on_active;
}

int tb_receiver_app_is_active(void) {
    return NSApp.isActive ? 1 : 0;
}

int tb_receiver_pointer_over_content(void) {
    @autoreleasepool {
        NSWindow *window = tb_receiver_content_window();
        return window.isOnActiveSpace &&
            NSMouseInRect(NSEvent.mouseLocation, [window contentRectForFrameRect:window.frame], NO);
    }
}

int tb_media_key_from_event(const void *cg_event, int *key, int *down) {
    @autoreleasepool {
        NSEvent *event = [NSEvent eventWithCGEvent:(CGEventRef)cg_event];
        /* Subtype 8 is NX_SUBTYPE_AUX_CONTROL_BUTTONS: the media keys. */
        if (event.type != NSEventTypeSystemDefined || event.subtype != 8) return 0;
        const NSInteger data1 = event.data1;
        *key = (int)((data1 & 0xFFFF0000) >> 16);
        *down = ((data1 & 0xFF00) >> 8) == 0xA;
        return 1;
    }
}
