#include "receiver_profile.h"

#include <stdio.h>
#include <string.h>

int tb_receiver_profile_from_dimensions(uint32_t logical_w,
                                        uint32_t logical_h,
                                        uint32_t panel_w,
                                        uint32_t panel_h,
                                        struct tb_receiver_profile *out) {
    if (!out || !panel_w || !panel_h) return -1;

    memset(out, 0, sizeof(*out));
    out->panel_w = panel_w;
    out->panel_h = panel_h;
    out->capture_w = panel_w;
    out->capture_h = panel_h;

    const int hi_dpi = logical_w && logical_h &&
        panel_w >= logical_w * 2 && panel_h >= logical_h * 2;
    out->hi_dpi = hi_dpi;
    out->mode_w = hi_dpi ? logical_w : panel_w;
    out->mode_h = hi_dpi ? logical_h : panel_h;
    return 0;
}

struct tb_receiver_caps tb_receiver_caps(bool monitor_only, bool on_thunderbolt) {
    const bool full = !monitor_only;
    return (struct tb_receiver_caps){
        .audio = full,
        .microphone = full && on_thunderbolt,
        .display_tweaks = full,
        .permissions = full,
        .keyboard = full && on_thunderbolt,
        .camera = full && on_thunderbolt,
    };
}

static const char *json_bool(bool value) {
    return value ? "true" : "false";
}

int tb_receiver_profile_json(const struct tb_receiver_profile *profile,
                             const struct tb_receiver_host *host,
                             struct tb_receiver_caps caps,
                             char *out, size_t cap) {
    if (!profile || !host || !out) return -1;

    /* Quotes and backslashes are escaped; control characters are dropped. */
    char name[256];
    size_t used = 0;
    for (const char *c = host->name ? host->name : ""; *c && used + 2 < sizeof(name); c++) {
        if (*c == '"' || *c == '\\') name[used++] = '\\';
        if ((unsigned char)*c >= 0x20) name[used++] = *c;
    }
    name[used] = '\0';

    const int len = snprintf(
        out, cap,
        "{\"receiverName\":\"%s\",\"panelWidth\":%u,\"panelHeight\":%u,"
        "\"modeWidth\":%u,\"modeHeight\":%u,\"refreshRate\":60,"
        "\"hiDPI\":%s,\"captureWidth\":%u,\"captureHeight\":%u,"
        "\"supportsHEVCDecode\":%s,\"supportsHEVCSoftwareDecode\":%s,\"supportsRawNV12\":true,"
        "\"supportsAudio\":%s,\"inputMonitoringTrusted\":%s,\"accessibilityTrusted\":%s,"
        "\"supportsNightShift\":%s,\"supportsTrueTone\":%s,\"supportsKeyboard\":%s,"
        "\"supportsCursorImage\":true,\"supportsVideoSlices\":true,\"supportsSequencedAudio\":true,"
        "\"supportsProbes\":true,\"supportsMicrophone\":%s,\"supportsCamera\":%s}",
        name,
        profile->panel_w, profile->panel_h,
        profile->mode_w, profile->mode_h,
        json_bool(profile->hi_dpi),
        profile->capture_w, profile->capture_h,
        json_bool(host->hevc_hardware),
        json_bool(host->hevc_software),
        json_bool(caps.audio),
        json_bool(caps.permissions && host->input_monitoring_trusted),
        json_bool(caps.permissions && host->accessibility_trusted),
        json_bool(caps.display_tweaks && host->night_shift),
        json_bool(caps.display_tweaks && host->true_tone),
        json_bool(caps.keyboard),
        json_bool(caps.microphone),
        json_bool(caps.camera));
    return len > 0 && (size_t)len < cap ? len : -1;
}
