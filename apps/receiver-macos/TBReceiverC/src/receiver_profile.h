/* receiver_profile.h: what this receiver tells the sender about itself.
 *
 * The sender reads one DISPLAY_PROFILE message and enables its own controls
 * from it. The receiver gates the same features on its side. Both read
 * struct tb_receiver_caps, so they cannot disagree. */

#ifndef TB_RECEIVER_PROFILE_H
#define TB_RECEIVER_PROFILE_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

struct tb_receiver_profile {
    uint32_t panel_w;
    uint32_t panel_h;
    uint32_t mode_w;
    uint32_t mode_h;
    uint32_t capture_w;
    uint32_t capture_h;
    int hi_dpi;
};

/* Build the DISPLAY_PROFILE dimensions from the receiver's logical desktop
 * mode and its native panel pixels. A Retina panel is advertised as HiDPI
 * only when its backing dimensions are at least 2x the logical mode. */
int tb_receiver_profile_from_dimensions(uint32_t logical_w,
                                        uint32_t logical_h,
                                        uint32_t panel_w,
                                        uint32_t panel_h,
                                        struct tb_receiver_profile *out);

/* What one session offers beyond video and the cursor. */
struct tb_receiver_caps {
    bool audio;          /* speaker PCM, volume, clipboard */
    bool microphone;     /* Thunderbolt link only */
    bool display_tweaks; /* Night Shift and True Tone, where the Mac has them */
    bool permissions;    /* reports Input Monitoring and Accessibility trust */
    bool keyboard;       /* Thunderbolt link only */
    bool camera;         /* Thunderbolt link only */
};

/* --monitor-only offers nothing. Otherwise everything, except that the
 * keyboard, the camera and the microphone need the sender on the Thunderbolt
 * link. The receiver listens on every interface and does not authenticate
 * the sender, so anything that reads from this Mac's surroundings stays on
 * the cable. */
struct tb_receiver_caps tb_receiver_caps(bool monitor_only, bool on_thunderbolt);

/* Facts about this Mac that the profile reports. */
struct tb_receiver_host {
    const char *name; /* NULL reads as empty */
    bool hevc_hardware, hevc_software;
    bool input_monitoring_trusted, accessibility_trusted;
    bool night_shift, true_tone;
};

/* Writes the DISPLAY_PROFILE payload, NUL-terminated. Returns its length, or
 * -1 when it does not fit in `cap` bytes. A host fact is reported only when
 * the session's caps cover it. */
int tb_receiver_profile_json(const struct tb_receiver_profile *profile,
                             const struct tb_receiver_host *host,
                             struct tb_receiver_caps caps,
                             char *out, size_t cap);

#endif
