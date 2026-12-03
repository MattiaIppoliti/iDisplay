#ifndef TB_KEYBOARD_CAPTURE_H
#define TB_KEYBOARD_CAPTURE_H
#include "proto.h"
#include <ApplicationServices/ApplicationServices.h>
#include <IOKit/hidsystem/IOLLEvent.h>

/* Translate physical transitions while preserving left/right modifiers. A
 * zero count leaves the event with the local Mac, including an unknown Fn key. */
struct tb_key_actions { uint8_t count, first, second; };

static inline struct tb_key_actions tb_key_actions(CGEventType type, uint16_t key,
                                                     CGEventFlags flags, int repeat) {
    if (key > 127) return (struct tb_key_actions){0};
    if (type == kCGEventKeyDown)
        return (struct tb_key_actions){1, repeat ? IDS_KEY_REPEAT : IDS_KEY_DOWN, 0};
    if (type == kCGEventKeyUp) return (struct tb_key_actions){1, IDS_KEY_UP, 0};
    if (type != kCGEventFlagsChanged) return (struct tb_key_actions){0};
    if (key == 0x39) return (struct tb_key_actions){2, IDS_KEY_DOWN, IDS_KEY_UP};
    CGEventFlags mask;
    switch (key) {
    case 0x37: mask = NX_DEVICELCMDKEYMASK; break;
    case 0x36: mask = NX_DEVICERCMDKEYMASK; break;
    case 0x38: mask = NX_DEVICELSHIFTKEYMASK; break;
    case 0x3C: mask = NX_DEVICERSHIFTKEYMASK; break;
    case 0x3A: mask = NX_DEVICELALTKEYMASK; break;
    case 0x3D: mask = NX_DEVICERALTKEYMASK; break;
    case 0x3B: mask = NX_DEVICELCTLKEYMASK; break;
    case 0x3E: mask = NX_DEVICERCTLKEYMASK; break;
    default: return (struct tb_key_actions){0};
    }
    return (struct tb_key_actions){1, (flags & mask) ? IDS_KEY_DOWN : IDS_KEY_UP, 0};
}
#endif
