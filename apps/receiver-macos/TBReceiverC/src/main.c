/* main.c — TBReceiver pure-C entry point.
 *
 * SDL input and presentation run on the main thread. Encoded video is decoded
 * on an ordered worker, SDL audio callbacks handle play/capture, and the
 * session writer sends microphone and keyboard packets independently.
 *
 * No ObjC. No Cocoa NSApplication. No autoreleasepool.
 * Crashes from objc_release/__CFAutoreleasePoolPop cannot happen here:
 * no Objective-C runtime objects are managed by us. SDL2 may use Cocoa
 * windowing internally on macOS, but with this minimal setup the OCLP-
 * triggered bug pattern (corrupt object in main-thread ARP) is dramatically
 * less likely than with SwiftUI / AppKit programmatic UIs.
 */

#include "net.h"
#include "return_link.h"
#include "tb_camera.h"
#include "link_reader.h"
#include <pthread.h>
#include "video_pipeline.h"
#include <dispatch/dispatch.h>
#include <stdatomic.h>
#include "../../../shared-c/playout.h"
#include "decoder.h"
#include "display.h"
#include "idle_watchdog.h"
#include "receiver_profile.h"
#include "proto.h"
#include "keyboard_capture.h"
#include "stop_reason.h"
#include "tb_gesture_bridge.h"
#include "tb_display_tweaks.h"
#include "tb_i18n.h"
#include "tb_status_menu.h"

#include <SDL.h>
#include <ApplicationServices/ApplicationServices.h>
#include <dns_sd.h>
#include <CoreFoundation/CoreFoundation.h>
#include <CoreGraphics/CoreGraphics.h>
#include <IOKit/hidsystem/IOLLEvent.h>
#include <CoreAudio/CoreAudio.h>
#include <CoreVideo/CoreVideo.h>
#include <poll.h>
#include <arpa/inet.h>

/* kAudioObjectPropertyElementMain is the macOS 12+ SDK spelling; older SDKs
 * only define kAudioObjectPropertyElementMaster (both are numerically 0). */
#ifndef kAudioObjectPropertyElementMain
#define kAudioObjectPropertyElementMain kAudioObjectPropertyElementMaster
#endif

#include <errno.h>
#include <limits.h>
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <stdarg.h>
#include <time.h>
#include <unistd.h>

#define AUDIO_BUF_CAP (192000) // 1 second buffer of 48000Hz stereo 16-bit PCM
#define MIC_PACKET_BYTES (1920) // 10 ms

/* Reap a connected sender that has gone completely silent. The sender
 * heartbeats every 2s and streams frames continuously, so 10s of silence
 * (5 missed heartbeats) means it died without a FIN. */
#define TB_SENDER_IDLE_TIMEOUT_MS 10000

struct app {
    struct tb_display *disp;
    struct tb_video *video;
    struct tb_reader *reader;
    int invalid_slice, reader_probes, have_audio_sequence;
    uint32_t audio_sequence;
    int reader_can_request_keyframe;
    uint64_t last_keyframe_request_ms;
    pthread_mutex_t speaker_lock;
    atomic_bool speaker_requested;
    struct tb_parser video_slices;

    int64_t video_stamp;
    uint32_t next_cursor_stamp, cursor_stamp, next_audio_stamp, audio_stamp;
    uint64_t audio_written, audio_sample;
    int probes_enabled;
    struct ids_latency keyboard_latency;
    uint64_t decoded_frames;
    uint64_t skipped_frames;
    uint64_t last_fps_decoded;
    uint64_t last_fps_skipped;

    struct tb_return_link *outgoing;
    int      server_fd;
    int      client_fd;

    uint64_t frames;
    uint64_t last_fps_tick_ms;
    uint64_t last_fps_count;
    uint64_t last_ip_check_ms;
    /* Last display-tweak state reported to the sender, so changes made on this
     * Mac (Control Center, System Settings) propagate back and the sender's
     * toggles stay truthful. -1 = nothing sent yet. */
    int      reported_night_shift;
    int      reported_true_tone;
    uint64_t last_tweak_poll_ms;

    uint64_t last_recv_ms;      /* idle watchdog: last time the sender sent anything */
    int      close_requested;
    int      have_video_frame;
    /* A real streaming session has begun (the sender sent a session packet, not
     * just a transient probe like a UI-language push). Gates the fullscreen
     * "connecting" splash so a bare/short-lived connection doesn't flash it. */
    int      session_active;

    char     ip_text[64];
    char     tb_ip_text[64];
    char     usb_ip_text[64];
    char     net_ip_text[64];
    char     ethernet_ip_text[64];
    char     wifi_ip_text[64];
    char     receiver_id[64];
    char     display_host[128]; /* short hostname (or hostname+IP), cached at startup */
    char     status_text[128];
    /* iDisplay: language key for the idle screen after the session ends. */
    char     stop_reason_key[64];
    char     sender_text[128];
    char     panel_text[128];
    char     mode_text[128];
    char     language_pref[8];
    char     language_text[96];
    char     permissions_text[160];
    char     sender_ui_language[8];
    char     input_control_mode[32];
    int      monitor_only;
    int      client_on_thunderbolt;
    int      camera_requested;
    int      keyboard_capture_active;
    int      last_input_monitoring_trusted;
    int      last_accessibility_trusted;
    uint64_t last_permissions_poll_ms;

    DNSServiceRef bonjour_ref;
    char     bonjour_name[128];
    /* External keyboard: a HID-level tap sees Command+Space, Command+Tab and
     * other system shortcuts before this Mac acts on them. */
    CFMachPortRef keyboard_tap;
    CFRunLoopSourceRef keyboard_tap_source;
    int      keyboard_tap_forwarding;
    uint64_t last_keyboard_access_check_ms;

    SDL_AudioDeviceID audio_device;
    uint64_t audio_retry_after_ms;

    uint8_t audio_buf[AUDIO_BUF_CAP];
    struct ids_playout speaker;

    /* The capture callback enqueues PCM on the session writer. */
    int     mic_requested;
    SDL_AudioDeviceID mic_device;
    uint64_t mic_retry_after_ms;
};

static void tb_receiver_input_log(const char *fmt, ...) {
    char message[1024];
    va_list args;
    va_start(args, fmt);
    vsnprintf(message, sizeof(message), fmt, args);
    va_end(args);

    fprintf(stderr, "%s\n", message);

    const char *home = getenv("HOME");
    if (!home || !*home) return;

    char dir[PATH_MAX];
    snprintf(dir, sizeof(dir), "%s/Library/Application Support/" TB_PRODUCT_NAME "/Logs", home);
    mkdir(dir, 0755);

    char path[PATH_MAX];
    snprintf(path, sizeof(path), "%s/input-debug.log", dir);
    FILE *f = fopen(path, "a");
    if (!f) return;

    time_t now = time(NULL);
    struct tm tm_now;
    localtime_r(&now, &tm_now);
    char timestamp[64];
    strftime(timestamp, sizeof(timestamp), "%Y-%m-%dT%H:%M:%S%z", &tm_now);
    fprintf(f, "%s %s\n", timestamp, message);
    fclose(f);
}

static volatile sig_atomic_t g_term = 0;
static void on_sigint(int s) { (void)s; g_term = 1; }

static uint64_t now_ms(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (uint64_t)ts.tv_sec * 1000ULL + ts.tv_nsec / 1000000ULL;
}

static void acknowledge(struct app *a, uint8_t type, uint32_t stamp) {
    if (!stamp) return;
    uint32_t be = htonl(stamp);
    uint8_t packet[] = {0, 0, 0, 6, TB_PKT_PROBE_ACK, type, 0, 0, 0, 0};
    memcpy(packet + 6, &be, 4);
    tb_return_send(a->outgoing, packet, sizeof(packet));
}

static void tb_copy_i18n(char *dest, size_t size, const char *key);
static void tb_format_i18n(char *dest,
                           size_t size,
                           const char *key,
                           const struct tb_i18n_pair *pairs,
                           size_t pair_count);
static void tb_set_receiver_mode_requested(char *dest,
                                           size_t size,
                                           int width,
                                           int height,
                                           const char *source,
                                           const char *preset,
                                           const char *codec);
static void tb_refresh_idle_localized_strings(struct app *a);
static void tb_receiver_load_language_preference(char *dest, size_t size);
static void tb_receiver_save_language_preference(const char *language_pref);
static void tb_receiver_apply_language_preference(struct app *a);
static void tb_receiver_cycle_language_preference(struct app *a);
static void tb_receiver_refresh_language_text(struct app *a);
static void tb_receiver_refresh_permissions_text(struct app *a);
static void tb_receiver_poll_permissions(struct app *a);
static int tb_receiver_input_monitoring_trusted(void);
static int tb_receiver_accessibility_trusted(void);
static void send_receiver_info(struct app *a);
static void tb_receiver_apply_input_control_mode(struct app *a, const uint8_t *payload, size_t len);
static void write_be32(uint8_t *dst, uint32_t value);
static void tb_receiver_send_display_tweaks_if_changed(struct app *a);

static int tb_receiver_is_valid_language_pref(const char *language_pref) {
    return language_pref &&
           (strcmp(language_pref, "auto") == 0 ||
            strcmp(language_pref, "it") == 0 ||
            strcmp(language_pref, "en") == 0 ||
            strcmp(language_pref, "de") == 0 ||
            strcmp(language_pref, "fr") == 0 ||
            strcmp(language_pref, "zh") == 0);
}

static void tb_receiver_settings_path(char *dest, size_t size) {
    const char *home = getenv("HOME");
    if (!dest || size == 0) return;
    dest[0] = '\0';
    if (!home || !*home) return;
    snprintf(dest, size, "%s/Library/Application Support/" TB_PRODUCT_NAME "/settings.json", home);
}

static void tb_receiver_ensure_settings_dir(void) {
    const char *home = getenv("HOME");
    if (!home || !*home) return;

    char path[PATH_MAX];
    snprintf(path, sizeof(path), "%s/Library", home);
    mkdir(path, 0755);
    snprintf(path, sizeof(path), "%s/Library/Application Support", home);
    mkdir(path, 0755);
    snprintf(path, sizeof(path), "%s/Library/Application Support/" TB_PRODUCT_NAME, home);
    mkdir(path, 0755);
}

static void tb_receiver_load_language_preference(char *dest, size_t size) {
    if (!dest || size == 0) return;
    snprintf(dest, size, "%s", "auto");

    char path[PATH_MAX];
    tb_receiver_settings_path(path, sizeof(path));
    if (!path[0]) return;

    FILE *fp = fopen(path, "rb");
    if (!fp) return;

    char buf[256];
    size_t n = fread(buf, 1, sizeof(buf) - 1, fp);
    fclose(fp);
    buf[n] = '\0';

    const char *pos = strstr(buf, "\"language\"");
    if (!pos) return;
    pos = strchr(pos, ':');
    if (!pos) return;
    pos = strchr(pos, '"');
    if (!pos) return;
    pos++;

    char code[8];
    size_t i = 0;
    while (*pos && *pos != '"' && i + 1 < sizeof(code)) code[i++] = *pos++;
    code[i] = '\0';

    if (tb_receiver_is_valid_language_pref(code)) {
        snprintf(dest, size, "%s", code);
    }
}

static void tb_receiver_save_language_preference(const char *language_pref) {
    if (!tb_receiver_is_valid_language_pref(language_pref)) return;
    tb_receiver_ensure_settings_dir();

    char path[PATH_MAX];
    tb_receiver_settings_path(path, sizeof(path));
    if (!path[0]) return;

    FILE *fp = fopen(path, "wb");
    if (!fp) return;
    fprintf(fp, "{\n  \"language\": \"%s\"\n}\n", language_pref);
    fclose(fp);
}

static const char *tb_receiver_language_display_name(const char *language_code) {
    if (!language_code || !*language_code) language_code = "en";
    if (strcmp(language_code, "it") == 0) return tb_i18n_get("common.language.italian");
    if (strcmp(language_code, "de") == 0) return tb_i18n_get("common.language.german");
    if (strcmp(language_code, "fr") == 0) return tb_i18n_get("common.language.french");
    if (strcmp(language_code, "zh") == 0) return tb_i18n_get("common.language.chinese");
    return tb_i18n_get("common.language.english");
}

static void tb_receiver_refresh_language_text(struct app *a) {
    if (!a) return;
    if (strcmp(a->language_pref, "auto") == 0) {
        snprintf(a->language_text,
                 sizeof(a->language_text),
                 "%s · %s",
                 tb_i18n_get("receiver.language.auto"),
                 tb_receiver_language_display_name(tb_i18n_current_language()));
    } else {
        snprintf(a->language_text,
                 sizeof(a->language_text),
                 "%s",
                 tb_receiver_language_display_name(a->language_pref));
    }
}

static void tb_receiver_refresh_permissions_text(struct app *a) {
    if (!a) return;
    if (a->monitor_only) {
        a->permissions_text[0] = '\0';
        return;
    }

    const int input_monitoring = (a->last_input_monitoring_trusted >= 0)
        ? a->last_input_monitoring_trusted
        : tb_receiver_input_monitoring_trusted();
    const int accessibility = (a->last_accessibility_trusted >= 0)
        ? a->last_accessibility_trusted
        : tb_receiver_accessibility_trusted();
    const char *lang = tb_i18n_current_language();

    if (lang && strncmp(lang, "it", 2) == 0) {
        snprintf(
            a->permissions_text,
            sizeof(a->permissions_text),
            "Monitoraggio input: %s   Accessibilità: %s",
            input_monitoring ? "OK" : "Mancante",
            accessibility ? "OK" : "Mancante"
        );
    } else if (lang && strncmp(lang, "de", 2) == 0) {
        snprintf(
            a->permissions_text,
            sizeof(a->permissions_text),
            "Input-Monitoring: %s   Bedienungshilfen: %s",
            input_monitoring ? "OK" : "Fehlt",
            accessibility ? "OK" : "Fehlt"
        );
    } else if (lang && strncmp(lang, "zh", 2) == 0) {
        snprintf(
            a->permissions_text,
            sizeof(a->permissions_text),
            "输入监控：%s   辅助功能：%s",
            input_monitoring ? "正常" : "缺失",
            accessibility ? "正常" : "缺失"
        );
    } else {
        snprintf(
            a->permissions_text,
            sizeof(a->permissions_text),
            "Input Monitoring: %s   Accessibility: %s",
            input_monitoring ? "OK" : "Missing",
            accessibility ? "OK" : "Missing"
        );
    }
}

static atomic_int permission_snapshot = -1;
static atomic_bool checking_permissions;

static void read_permissions(void *unused) {
    (void)unused;
    int mask = tb_receiver_input_monitoring_trusted() | (tb_receiver_accessibility_trusted() << 1);
    atomic_store(&permission_snapshot, mask);
    atomic_store(&checking_permissions, false);
}

static void tb_receiver_poll_permissions(struct app *a) {
    if (!a) return;

    if (!atomic_exchange(&checking_permissions, true))
        dispatch_async_f(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), NULL, read_permissions);
    int mask = atomic_load(&permission_snapshot);
    if (mask < 0) return;
    const int input_monitoring = mask & 1;
    const int accessibility = (mask >> 1) & 1;

    const int changed =
        input_monitoring != a->last_input_monitoring_trusted ||
        accessibility != a->last_accessibility_trusted;

    a->last_input_monitoring_trusted = input_monitoring;
    a->last_accessibility_trusted = accessibility;

    if (!changed) return;

    tb_receiver_refresh_permissions_text(a);
    if (a->client_fd >= 0) {
        send_receiver_info(a);
    }
    tb_receiver_input_log("[input] permission state changed inputMonitoring=%s accessibility=%s",
                          input_monitoring ? "true" : "false",
                          accessibility ? "true" : "false");
}

static void tb_receiver_apply_language_preference(struct app *a) {
    if (!a) return;

    if (strcmp(a->language_pref, "auto") == 0) {
        if (a->sender_ui_language[0] != '\0') {
            tb_i18n_set_runtime_language(a->sender_ui_language);
        } else {
            tb_i18n_set_runtime_language("auto");
        }
    } else {
        tb_i18n_set_runtime_language(a->language_pref);
    }

    tb_refresh_idle_localized_strings(a);
    tb_receiver_refresh_language_text(a);
    tb_receiver_refresh_permissions_text(a);
}

static int tb_receiver_input_monitoring_trusted(void) {
    return CGPreflightListenEventAccess() ? 1 : 0;
}

static int tb_receiver_accessibility_trusted(void) {
    return AXIsProcessTrusted() ? 1 : 0;
}

static void tb_receiver_cycle_language_preference(struct app *a) {
    if (!a) return;

    if (strcmp(a->language_pref, "auto") == 0) {
        snprintf(a->language_pref, sizeof(a->language_pref), "%s", "it");
    } else if (strcmp(a->language_pref, "it") == 0) {
        snprintf(a->language_pref, sizeof(a->language_pref), "%s", "en");
    } else if (strcmp(a->language_pref, "en") == 0) {
        snprintf(a->language_pref, sizeof(a->language_pref), "%s", "de");
    } else if (strcmp(a->language_pref, "de") == 0) {
        snprintf(a->language_pref, sizeof(a->language_pref), "%s", "fr");
    } else if (strcmp(a->language_pref, "fr") == 0) {
        snprintf(a->language_pref, sizeof(a->language_pref), "%s", "zh");
    } else {
        snprintf(a->language_pref, sizeof(a->language_pref), "%s", "auto");
    }

    tb_receiver_save_language_preference(a->language_pref);
    tb_receiver_apply_language_preference(a);
}

static void tb_refresh_idle_localized_strings(struct app *a) {
    if (!a) return;
    tb_copy_i18n(a->status_text, sizeof(a->status_text), "receiver.status.waiting_for_sender");
    tb_copy_i18n(a->sender_text, sizeof(a->sender_text), "receiver.status.waiting");
    tb_copy_i18n(a->mode_text, sizeof(a->mode_text), "receiver.mode.default");
    tb_receiver_refresh_permissions_text(a);
    if (a->ip_text[0] == '\0') {
        tb_copy_i18n(a->ip_text, sizeof(a->ip_text), "receiver.network.not_detected");
    }
}

static void tb_copy_i18n(char *dest, size_t size, const char *key) {
    if (!dest || size == 0) return;
    snprintf(dest, size, "%s", tb_i18n_get(key));
}

static void tb_format_i18n(char *dest,
                           size_t size,
                           const char *key,
                           const struct tb_i18n_pair *pairs,
                           size_t pair_count) {
    tb_i18n_format(dest, size, key, pairs, pair_count);
}

static void tb_set_receiver_mode_requested(char *dest,
                                           size_t size,
                                           int width,
                                           int height,
                                           const char *source,
                                           const char *preset,
                                           const char *codec) {
    char width_text[16];
    char height_text[16];
    snprintf(width_text, sizeof(width_text), "%d", width);
    snprintf(height_text, sizeof(height_text), "%d", height);

    struct tb_i18n_pair pairs[] = {
        { "width", width_text },
        { "height", height_text },
        { "source", source ? source : "" },
        { "preset", preset ? preset : "" },
        { "codec", codec ? codec : "" }
    };

    if (width > 0 && height > 0 && source && *source && preset && *preset && codec && *codec) {
        tb_format_i18n(dest, size, "receiver.mode.requested_source_preset_codec", pairs, 5);
    } else if (width > 0 && height > 0 && preset && *preset && codec && *codec) {
        tb_format_i18n(dest, size, "receiver.mode.requested_preset_codec", pairs, 5);
    } else if (width > 0 && height > 0 && preset && *preset) {
        tb_format_i18n(dest, size, "receiver.mode.requested_preset", pairs, 5);
    } else if (width > 0 && height > 0 && codec && *codec) {
        tb_format_i18n(dest, size, "receiver.mode.requested_codec", pairs, 5);
    } else if (width > 0 && height > 0) {
        tb_format_i18n(dest, size, "receiver.mode.requested", pairs, 5);
    }
}

static void bonjour_deinit(struct app *a) {
    if (a->bonjour_ref) {
        DNSServiceRefDeallocate(a->bonjour_ref);
        a->bonjour_ref = NULL;
    }
}

static int tb_receiver_load_or_create_id(char *dest, size_t size, CFStringRef app_id) {
    if (!dest || size == 0) return -1;
    dest[0] = '\0';
    if (size < 37 || !app_id) return -1;

    CFStringRef key = CFSTR("receiverID");
    CFPropertyListRef stored = CFPreferencesCopyAppValue(key, app_id);
    CFUUIDRef uuid = NULL;
    if (stored && CFGetTypeID(stored) == CFStringGetTypeID() &&
        CFStringGetLength((CFStringRef)stored) == 36) {
        uuid = CFUUIDCreateFromString(kCFAllocatorDefault, (CFStringRef)stored);
    }
    if (stored) CFRelease(stored);

    const Boolean needs_persistence = uuid == NULL;
    if (!uuid) uuid = CFUUIDCreate(kCFAllocatorDefault);
    if (!uuid) return -1;
    CFStringRef value = CFUUIDCreateString(kCFAllocatorDefault, uuid);
    CFRelease(uuid);
    if (!value) return -1;

    const Boolean copied = CFStringGetCString(value, dest, (CFIndex)size, kCFStringEncodingUTF8);
    Boolean persisted = true;
    if (copied && dest[0] != '\0' && needs_persistence) {
        CFPreferencesSetAppValue(key, value, app_id);
        persisted = CFPreferencesAppSynchronize(app_id);
    }
    CFRelease(value);
    if (!copied || !persisted) {
        dest[0] = '\0';
        return -1;
    }
    return dest[0] != '\0' ? 0 : -1;
}

static void on_bonjour_register(DNSServiceRef sdRef,
                                DNSServiceFlags flags,
                                DNSServiceErrorType errorCode,
                                const char *name,
                                const char *regtype,
                                const char *domain,
                                void *context) {
    (void)sdRef;
    (void)flags;
    (void)context;
    if (errorCode == kDNSServiceErr_NoError) {
        fprintf(stderr, "[bonjour] published %s.%s%s\n", name ? name : TB_PRODUCT_NAME, regtype ? regtype : "", domain ? domain : "");
    } else {
        fprintf(stderr, "[bonjour] register failed: %d\n", (int)errorCode);
    }
}

static void bonjour_update(struct app *a, uint16_t port) {
    bonjour_deinit(a);

    if (a->ip_text[0] == '\0' || strcmp(a->ip_text, tb_i18n_get("receiver.network.not_detected")) == 0) return;

    TXTRecordRef txt;
    TXTRecordCreate(&txt, 0, NULL);
    TXTRecordSetValue(&txt, "name", (uint8_t)strlen(a->bonjour_name), a->bonjour_name);
    if (a->receiver_id[0] != '\0') {
        TXTRecordSetValue(&txt, "receiverID", (uint8_t)strlen(a->receiver_id), a->receiver_id);
    }
    TXTRecordSetValue(&txt, "ip", (uint8_t)strlen(a->ip_text), a->ip_text);
    if (a->tb_ip_text[0] != '\0') {
        TXTRecordSetValue(&txt, "tbIP", (uint8_t)strlen(a->tb_ip_text), a->tb_ip_text);
    }
    if (a->usb_ip_text[0] != '\0') {
        TXTRecordSetValue(&txt, "usbIP", (uint8_t)strlen(a->usb_ip_text), a->usb_ip_text);
    }
    if (a->net_ip_text[0] != '\0') {
        TXTRecordSetValue(&txt, "netIP", (uint8_t)strlen(a->net_ip_text), a->net_ip_text);
    }
    if (a->ethernet_ip_text[0] != '\0') {
        TXTRecordSetValue(&txt, "ethernetIP", (uint8_t)strlen(a->ethernet_ip_text), a->ethernet_ip_text);
    }
    if (a->wifi_ip_text[0] != '\0') {
        TXTRecordSetValue(&txt, "wifiIP", (uint8_t)strlen(a->wifi_ip_text), a->wifi_ip_text);
    }
    TXTRecordSetValue(&txt, "panel", (uint8_t)strlen(a->panel_text), a->panel_text);
    TXTRecordSetValue(&txt, "version", (uint8_t)strlen(TB_RECEIVER_VERSION), TB_RECEIVER_VERSION);
    TXTRecordSetValue(&txt, "supportsHEVCDecode", 1, tb_dec_supports_hevc_hwdecode() ? "1" : "0");
    TXTRecordSetValue(&txt, "supportsHEVCSoftwareDecode", 1, tb_dec_supports_hevc_softwaredecode() ? "1" : "0");
    TXTRecordSetValue(&txt, "supportsRawNV12", 1, "1");

    struct tb_display_info info;
    if (tb_disp_get_info(a->disp, &info) == 0) {
        char panel_w[16];
        char panel_h[16];
        snprintf(panel_w, sizeof(panel_w), "%u", info.active_w);
        snprintf(panel_h, sizeof(panel_h), "%u", info.active_h);
        TXTRecordSetValue(&txt, "panelWidth", (uint8_t)strlen(panel_w), panel_w);
        TXTRecordSetValue(&txt, "panelHeight", (uint8_t)strlen(panel_h), panel_h);
    }

    DNSServiceErrorType err = DNSServiceRegister(
        &a->bonjour_ref,
        0,
        0,
        a->bonjour_name,
        "_idisplay-rx._tcp",
        "local.",
        NULL,
        htons(port),
        TXTRecordGetLength(&txt),
        TXTRecordGetBytesPtr(&txt),
        on_bonjour_register,
        a
    );
    TXTRecordDeallocate(&txt);

    if (err != kDNSServiceErr_NoError) {
        fprintf(stderr, "[bonjour] unable to publish receiver service: %d\n", (int)err);
        bonjour_deinit(a);
    }
}

static void extract_json_string_field(const uint8_t *payload,
                                      size_t len,
                                      const char *key,
                                      char *out,
                                      size_t out_size) {
    if (!payload || !key || !out || out_size == 0) return;
    out[0] = '\0';

    const char *text = (const char *)payload;
    const char *pos = strstr(text, key);
    if (!pos) return;

    pos = strchr(pos, ':');
    if (!pos) return;
    pos = strchr(pos, '"');
    if (!pos) return;
    pos++;

    size_t i = 0;
    while ((size_t)(pos - text) < len && *pos && *pos != '"' && i + 1 < out_size) {
        if (*pos == '\\' && (size_t)(pos - text + 1) < len && pos[1] != '\0') pos++;
        out[i++] = *pos++;
    }
    out[i] = '\0';
}

static int extract_json_int_field(const uint8_t *payload,
                                  size_t len,
                                  const char *key,
                                  int *out_value) {
    if (!payload || !key || !out_value) return 0;

    const char *text = (const char *)payload;
    const char *pos = strstr(text, key);
    if (!pos) return 0;

    pos = strchr(pos, ':');
    if (!pos) return 0;
    pos++;
    while ((size_t)(pos - text) < len && (*pos == ' ' || *pos == '\t')) pos++;
    if ((size_t)(pos - text) >= len) return 0;

    char *end = NULL;
    long value = strtol(pos, &end, 10);
    if (end == pos) return 0;
    *out_value = (int)value;
    return 1;
}

static int extract_json_bool_field(const uint8_t *payload,
                                   size_t len,
                                   const char *key,
                                   int *out_value) {
    if (!payload || !key || !out_value) return 0;

    const char *text = (const char *)payload;
    const char *pos = strstr(text, key);
    if (!pos) return 0;

    pos = strchr(pos, ':');
    if (!pos) return 0;
    pos++;
    while ((size_t)(pos - text) < len && (*pos == ' ' || *pos == '\t')) pos++;
    if ((size_t)(pos - text) >= len) return 0;

    if (strncmp(pos, "true", 4) == 0) {
        *out_value = 1;
        return 1;
    }
    if (strncmp(pos, "false", 5) == 0) {
        *out_value = 0;
        return 1;
    }
    return extract_json_int_field(payload, len, key, out_value);
}

static int extract_json_double_field(const uint8_t *payload,
                                     size_t len,
                                     const char *key,
                                     double *out_value) {
    if (!payload || !key || !out_value) return 0;

    const char *text = (const char *)payload;
    const char *pos = strstr(text, key);
    if (!pos) return 0;

    pos = strchr(pos, ':');
    if (!pos) return 0;
    pos++;
    while ((size_t)(pos - text) < len && (*pos == ' ' || *pos == '\t')) pos++;
    if ((size_t)(pos - text) >= len) return 0;

    char *end = NULL;
    double value = strtod(pos, &end);
    if (end == pos) return 0;
    *out_value = value;
    return 1;
}

static void tb_receiver_apply_input_control_mode(struct app *a, const uint8_t *payload, size_t len) {
    char mode[32];
    mode[0] = '\0';
    extract_json_string_field(payload, len, "\"mode\"", mode, sizeof(mode));
    snprintf(a->input_control_mode, sizeof(a->input_control_mode), "%s",
             strcmp(mode, "keyboardOnly") == 0 ? "keyboardOnly" : "off");
}

/* ---- Callbacks: decoder → display ------------------------------------ */

static int on_frame(const uint8_t *y, int y_stride,
                     const uint8_t *uv, int uv_stride,
                     int w, int h, void *ud) {
    struct app *a = (struct app *)ud;
    a->session_active = 1;
    if (!tb_disp_render_nv12(a->disp, y, y_stride, uv, uv_stride, w, h)) return 0;
    a->have_video_frame = 1;
    tb_copy_i18n(a->status_text, sizeof(a->status_text), "receiver.status.stream_active");
    {
        char width_text[16];
        char height_text[16];
        struct tb_i18n_pair pairs[] = {
            { "width", width_text },
            { "height", height_text }
        };
        snprintf(width_text, sizeof(width_text), "%d", w);
        snprintf(height_text, sizeof(height_text), "%d", h);
        tb_format_i18n(a->mode_text, sizeof(a->mode_text), "receiver.mode.receiving", pairs, 2);
    }
    a->frames++;
    return 1;
}

/* Upload + present the newest decoded frame, if any. Called once per main
 * loop iteration, after the socket has been drained. */
static void present_pending_frame(struct app *a) {
    int64_t stamp;
    CVPixelBufferRef pb = tb_video_take(a->video, &stamp, &a->decoded_frames, &a->skipped_frames);
    if (!pb) return;
    if (CVPixelBufferLockBaseAddress(pb, kCVPixelBufferLock_ReadOnly) == 0) {
        const uint8_t *y  = (const uint8_t *)CVPixelBufferGetBaseAddressOfPlane(pb, 0);
        size_t         ys =                  CVPixelBufferGetBytesPerRowOfPlane(pb, 0);
        const uint8_t *uv = (const uint8_t *)CVPixelBufferGetBaseAddressOfPlane(pb, 1);
        size_t         us =                  CVPixelBufferGetBytesPerRowOfPlane(pb, 1);
        int w = (int)CVPixelBufferGetWidth(pb);
        int h = (int)CVPixelBufferGetHeight(pb);
        if (y && uv && w > 0 && h > 0) {
            if (on_frame(y, (int)ys, uv, (int)us, w, h, a))
                acknowledge(a, TB_PKT_FRAME, (uint32_t)stamp);
        }
        CVPixelBufferUnlockBaseAddress(pb, kCVPixelBufferLock_ReadOnly);
    }
    CVPixelBufferRelease(pb);
}

/* Raw passthrough: render received NV12 planes directly, bypassing the decoder.
 * Payload: [1: format=1(NV12)][BE32 w][BE32 h][BE32 yStride][BE32 uvStride]
 *          [Y plane: yStride*h][CbCr plane: uvStride*(h/2)] */
static void handle_raw_frame(struct app *a, const uint8_t *p, size_t len) {
    if (len < 17) return;
    if (p[0] != 1) return; /* only NV12 is supported */
    uint32_t w  = ((uint32_t)p[1]  << 24) | ((uint32_t)p[2]  << 16) | ((uint32_t)p[3]  << 8) | (uint32_t)p[4];
    uint32_t h  = ((uint32_t)p[5]  << 24) | ((uint32_t)p[6]  << 16) | ((uint32_t)p[7]  << 8) | (uint32_t)p[8];
    uint32_t ys = ((uint32_t)p[9]  << 24) | ((uint32_t)p[10] << 16) | ((uint32_t)p[11] << 8) | (uint32_t)p[12];
    uint32_t us = ((uint32_t)p[13] << 24) | ((uint32_t)p[14] << 16) | ((uint32_t)p[15] << 8) | (uint32_t)p[16];
    /* Keep malformed peer data from turning into oversized stride arithmetic or
     * an out-of-bounds render. TargetBridge RAW is intentionally limited to
     * practical 4:2:0 display sizes and the protocol packet cap. */
    if (w == 0 || h == 0 || (w & 1) || (h & 1) ||
        w > 8192 || h > 8192 || ys < w || us < w ||
        ys > 16384 || us > 16384) return;
    size_t y_size  = (size_t)ys * h;
    size_t uv_size = (size_t)us * (h / 2);
    size_t payload_size = len - 17;
    if (y_size > payload_size || uv_size > payload_size - y_size) return;
    const uint8_t *y  = p + 17;
    const uint8_t *uv = y + y_size;

    a->session_active = 1;
    if (!tb_disp_render_nv12(a->disp, y, (int)ys, uv, (int)us, (int)w, (int)h)) return;
    a->have_video_frame = 1;
    tb_copy_i18n(a->status_text, sizeof(a->status_text), "receiver.status.stream_active");
    {
        char width_text[16];
        char height_text[16];
        struct tb_i18n_pair pairs[] = {
            { "width", width_text },
            { "height", height_text }
        };
        snprintf(width_text, sizeof(width_text), "%u", w);
        snprintf(height_text, sizeof(height_text), "%u", h);
        tb_format_i18n(a->mode_text, sizeof(a->mode_text), "receiver.mode.receiving", pairs, 2);
    }
    a->frames++;
}

static void audio_callback(void *userdata, Uint8 *stream, int len) {
    struct app *a = userdata;
    pthread_mutex_lock(&a->speaker_lock);
    size_t n = ids_playout_read(&a->speaker, stream, (size_t)len / 4, 480);
    uint64_t end = a->audio_written - a->speaker.count;
    if (a->audio_stamp && a->audio_sample < end) {
        if (a->audio_sample >= end - n) acknowledge(a, TB_PKT_AUDIO_FRAME, a->audio_stamp);
        a->audio_stamp = 0;
    }
    pthread_mutex_unlock(&a->speaker_lock);
}

/* Keep the output device closed while Receiver is waiting for a Sender.  On
 * macOS an open SDL output device is enough for coreaudiod to assert
 * PreventUserIdleSystemSleep, even when the callback only produces silence.
 * Opening lazily also means sessions with audio disabled never touch the
 * system output device. */
static int tb_audio_open_for_frame(struct app *a) {
    if (!a) return 0;
    if (a->audio_device != 0) return 1;

    uint64_t now = now_ms();
    if (now < a->audio_retry_after_ms) return 0;

    SDL_AudioSpec spec;
    SDL_zero(spec);
    spec.freq = 48000;
    spec.format = AUDIO_S16LSB;
    spec.channels = 2;
    spec.samples = 512;
    spec.callback = audio_callback;
    spec.userdata = a;

    SDL_AudioSpec obtained;
    SDL_zero(obtained);
    if (SDL_InitSubSystem(SDL_INIT_AUDIO) == 0) {
        a->audio_device = SDL_OpenAudioDevice(NULL, 0, &spec, &obtained, 0);
        if (!a->audio_device) SDL_QuitSubSystem(SDL_INIT_AUDIO);
    }
    if (a->audio_device == 0) {
        /* Audio packets arrive frequently.  Avoid retrying (and logging) for
         * every packet if the output device is temporarily unavailable. */
        a->audio_retry_after_ms = now + 5000;
        fprintf(stderr, "[main] warning: SDL_OpenAudioDevice failed: %s; retrying in 5s\n",
                SDL_GetError());
        return 0;
    }

    a->audio_retry_after_ms = 0;
    fprintf(stderr,
            "[main] SDL audio device opened on first audio frame: "
            "48000Hz stereo 16-bit PCM (obtained %d samples)\n",
            obtained.samples);
    return 1;
}

static void tb_audio_close_for_idle(struct app *a) {
    if (!a) return;

    if (a->audio_device != 0) {
        SDL_CloseAudioDevice(a->audio_device);
        a->audio_device = 0;
        SDL_QuitSubSystem(SDL_INIT_AUDIO);
        fprintf(stderr, "[main] SDL audio device closed for idle Receiver\n");
    }

    a->speaker = ids_playout_init(a->audio_buf, AUDIO_BUF_CAP / 4, 4);
    a->audio_retry_after_ms = 0;
}

/* ---- Microphone for the sender --------------------------------------- */

static void mic_callback(void *userdata, Uint8 *stream, int len) {
    struct app *a = (struct app *)userdata;
    uint8_t packet[TB_HDR_BYTES + MIC_PACKET_BYTES];
    packet[4] = TB_PKT_MIC_FRAME;
    while (len >= 4) {
        int bytes = len < MIC_PACKET_BYTES ? len - len % 4 : MIC_PACKET_BYTES;
        write_be32(packet, (uint32_t)(bytes + 1));
        memcpy(packet + TB_HDR_BYTES, stream, (size_t)bytes);
        if (tb_return_send(a->outgoing, packet, TB_HDR_BYTES + (size_t)bytes) < 0) break;
        stream += bytes;
        len -= bytes;
    }
}

static void tb_mic_close(struct app *a) {
    if (a->mic_device == 0) return;
    SDL_CloseAudioDevice(a->mic_device);
    a->mic_device = 0;
    SDL_QuitSubSystem(SDL_INIT_AUDIO);
    fprintf(stderr, "[mic] microphone closed\n");
}

/* Opening the default input the first time asks macOS for microphone
 * access; until the user allows it the device delivers silence. */
static void tb_mic_open(struct app *a) {
    if (a->mic_device != 0) return;
    const uint64_t now = now_ms();
    if (now < a->mic_retry_after_ms) return;
    if (SDL_InitSubSystem(SDL_INIT_AUDIO) != 0) {
        a->mic_retry_after_ms = now + 5000;
        return;
    }
    SDL_AudioSpec spec;
    SDL_zero(spec);
    spec.freq = 48000;
    spec.format = AUDIO_S16LSB;
    spec.channels = 2;
    spec.samples = 480;
    spec.callback = mic_callback;
    spec.userdata = a;
    a->mic_device = SDL_OpenAudioDevice(NULL, 1, &spec, NULL, 0);
    if (a->mic_device == 0) {
        fprintf(stderr, "[mic] could not open the microphone: %s; retrying in 5s\n", SDL_GetError());
        SDL_QuitSubSystem(SDL_INIT_AUDIO);
        a->mic_retry_after_ms = now + 5000;
        return;
    }
    SDL_PauseAudioDevice(a->mic_device, 0);
    fprintf(stderr, "[mic] microphone open for the sender\n");
}

static void tb_mic_update(struct app *a) {
    const int active = a->mic_requested && a->client_fd >= 0 && !a->monitor_only;
    if (active) tb_mic_open(a);
    else tb_mic_close(a);
}

/* Drive the receiver's master output volume knob (with the system volume HUD).
 * level is clamped to 0.0..1.0. Sets the default output device's scalar volume,
 * preferring the master element and falling back to per-channel when a device
 * has no master volume control. Safe to call from the network/parser thread. */
static void tb_set_system_volume(double level) {
    if (level < 0.0) level = 0.0;
    if (level > 1.0) level = 1.0;
    Float32 vol = (Float32)level;

    AudioObjectPropertyAddress dev_addr = {
        kAudioHardwarePropertyDefaultOutputDevice,
        kAudioObjectPropertyScopeGlobal,
        kAudioObjectPropertyElementMain
    };
    AudioDeviceID device = kAudioObjectUnknown;
    UInt32 size = sizeof(device);
    if (AudioObjectGetPropertyData(kAudioObjectSystemObject, &dev_addr, 0, NULL,
                                   &size, &device) != noErr ||
        device == kAudioObjectUnknown) {
        return;
    }

    AudioObjectPropertyAddress vol_addr = {
        kAudioDevicePropertyVolumeScalar,
        kAudioDevicePropertyScopeOutput,
        kAudioObjectPropertyElementMain   /* element 0 = master */
    };
    Boolean settable = false;
    if (AudioObjectHasProperty(device, &vol_addr) &&
        AudioObjectIsPropertySettable(device, &vol_addr, &settable) == noErr &&
        settable) {
        AudioObjectSetPropertyData(device, &vol_addr, 0, NULL, sizeof(vol), &vol);
        return;
    }

    /* No master element — set the left/right channels individually. */
    for (UInt32 ch = 1; ch <= 2; ch++) {
        vol_addr.mElement = ch;
        settable = false;
        if (AudioObjectHasProperty(device, &vol_addr) &&
            AudioObjectIsPropertySettable(device, &vol_addr, &settable) == noErr &&
            settable) {
            AudioObjectSetPropertyData(device, &vol_addr, 0, NULL, sizeof(vol), &vol);
        }
    }
}

/* ---- Callbacks: parser → decoder ------------------------------------- */

static void on_packet(uint8_t type, const uint8_t *payload, size_t len, void *ud) {
    struct app *a = (struct app *)ud;
    if (a->monitor_only) {
        switch (type) {
        case TB_PKT_AUDIO_FRAME:
        case TB_PKT_VOLUME:
        case TB_PKT_CLIPBOARD:
        case TB_PKT_INPUT_CONTROL:
        case TB_PKT_INPUT_EVENT:
        case TB_PKT_DISPLAY_TWEAKS:
        case TB_PKT_MIC_CONTROL:
        case TB_PKT_CAMERA_CONTROL:
            return;
        }
    }
    switch (type) {
    case TB_PKT_UI_LANGUAGE:
        {
            char ui_language[16];
            ui_language[0] = '\0';
            extract_json_string_field(payload, len, "\"uiLanguage\"", ui_language, sizeof(ui_language));
            if (ui_language[0] != '\0') {
                snprintf(a->sender_ui_language, sizeof(a->sender_ui_language), "%s", ui_language);
                if (strcmp(a->language_pref, "auto") == 0) {
                    tb_i18n_set_runtime_language(ui_language);
                }
                if (a->client_fd < 0 || !a->have_video_frame) {
                    tb_refresh_idle_localized_strings(a);
                }
            }
        }
        break;
    case TB_PKT_HELLO_RECEIVER:
        (void)extract_json_bool_field(payload, len, "\"supportsProbes\"", &a->probes_enabled);
        extract_json_string_field(payload, len, "\"senderName\"", a->sender_text, sizeof(a->sender_text));
        {
            char ui_language[16];
            ui_language[0] = '\0';
            extract_json_string_field(payload, len, "\"uiLanguage\"", ui_language, sizeof(ui_language));
            if (ui_language[0] != '\0') {
                snprintf(a->sender_ui_language, sizeof(a->sender_ui_language), "%s", ui_language);
                if (strcmp(a->language_pref, "auto") == 0) {
                    tb_i18n_set_runtime_language(ui_language);
                }
            }
        }
        if (a->sender_text[0] == '\0') {
            tb_copy_i18n(a->sender_text, sizeof(a->sender_text), "receiver.status.sender_connected");
        }
        {
            char preset[64];
            char source[64];
            char codec[64];
            int capture_w = 0;
            int capture_h = 0;
            preset[0] = '\0';
            source[0] = '\0';
            codec[0] = '\0';
            extract_json_string_field(payload, len, "\"capturePreset\"", preset, sizeof(preset));
            extract_json_string_field(payload, len, "\"captureSource\"", source, sizeof(source));
            extract_json_string_field(payload, len, "\"codec\"", codec, sizeof(codec));
            (void)extract_json_int_field(payload, len, "\"captureWidth\"", &capture_w);
            (void)extract_json_int_field(payload, len, "\"captureHeight\"", &capture_h);

            tb_set_receiver_mode_requested(a->mode_text, sizeof(a->mode_text), capture_w, capture_h, source, preset, codec);
        }
        a->session_active = 1;
        fprintf(stderr, "[main] hello from sender\n");
        tb_copy_i18n(a->status_text, sizeof(a->status_text), "receiver.status.sender_connected_profile_sent");
        break;
    case TB_PKT_CREATE_SESSION_ACK:
        a->session_active = 1;
        fprintf(stderr, "[main] sender session ack: %.*s\n", (int)len, (const char *)payload);
        tb_copy_i18n(a->status_text, sizeof(a->status_text), "receiver.status.session_accepted_waiting_frames");
        break;
    case TB_PKT_PROBE:
    case TB_PKT_PROBE_ACK:
        if (a->probes_enabled && len == 5) {
            uint32_t be;
            memcpy(&be, payload + 1, sizeof(be));
            uint32_t stamp = ntohl(be);
            if (type == TB_PKT_PROBE_ACK && payload[0] == TB_PKT_KEYBOARD_EVENT) {
                struct ids_latency *p = &a->keyboard_latency;
                if (ids_probe_echo(p, stamp, (uint32_t)now_ms()) &&
                    (p->acknowledged == 1 || p->acknowledged % 20 == 0))
                    fprintf(stderr, "[input] effect+ack keyboard p50=%u p95=%u ms samples=%llu/%llu\n",
                            ids_probe_percentile(p, 50), ids_probe_percentile(p, 95),
                            (unsigned long long)p->acknowledged, (unsigned long long)p->offered);
            } else if (type == TB_PKT_PROBE) {
                switch (payload[0]) {
                case TB_PKT_CURSOR: a->next_cursor_stamp = stamp; break;
                }
            }
        }
        break;
    case TB_PKT_RAW_FRAME:
        a->session_active = 1;
        handle_raw_frame(a, payload, len);
        break;
    case TB_PKT_CURSOR:
        {
            int x = 0;
            int y = 0;
            int w = 0;
            int h = 0;
            int visible = 0;
            int type = 0;
            int large = 0;
            (void)extract_json_int_field(payload, len, "\"x\"", &x);
            (void)extract_json_int_field(payload, len, "\"y\"", &y);
            (void)extract_json_int_field(payload, len, "\"width\"", &w);
            (void)extract_json_int_field(payload, len, "\"height\"", &h);
            (void)extract_json_bool_field(payload, len, "\"visible\"", &visible);
            (void)extract_json_int_field(payload, len, "\"type\"", &type);
            (void)extract_json_bool_field(payload, len, "\"large\"", &large);
            a->cursor_stamp = a->next_cursor_stamp;
            a->next_cursor_stamp = 0;
            tb_disp_set_cursor(a->disp, x, y, w, h, visible, type, large);
        }
        break;
    case TB_PKT_CURSOR_IMAGE:
        if (len >= 10) {
            const int w = (payload[0] << 8) | payload[1];
            const int h = (payload[2] << 8) | payload[3];
            const int hot_x = (payload[4] << 8) | payload[5];
            const int hot_y = (payload[6] << 8) | payload[7];
            const int scale = (payload[8] << 8) | payload[9];
            if (w > 0 && h > 0 && w <= 1024 && h <= 1024 &&
                len == 10 + (size_t)w * (size_t)h * 4) {
                tb_disp_set_cursor_image(a->disp, payload + 10, w, h, hot_x, hot_y, scale);
            }
        }
        break;
    case TB_PKT_BRIGHTNESS:
        {
            double level = 1.0;
            (void)extract_json_double_field(payload, len, "\"level\"", &level);
            tb_disp_set_brightness(a->disp, level);
        }
        break;
    case TB_PKT_DISPLAY_TWEAKS:
        {
            /* Absent fields are left alone rather than defaulted, so the sender
             * can change one without disturbing the other. */
            int night = 0, tone = 0;
            if (extract_json_bool_field(payload, len, "\"nightShift\"", &night)) {
                tb_night_shift_set(night);
            }
            if (extract_json_bool_field(payload, len, "\"trueTone\"", &tone)) {
                tb_true_tone_set(tone);
            }
        }
        break;
    case TB_PKT_VOLUME:
        {
            double level = 1.0;
            (void)extract_json_double_field(payload, len, "\"level\"", &level);
            tb_set_system_volume(level);
        }
        break;
    case TB_PKT_INPUT_CONTROL:
        tb_receiver_apply_input_control_mode(a, payload, len);
        break;
    case TB_PKT_CAMERA_CONTROL:
        a->camera_requested = a->client_on_thunderbolt && len == 1 && payload[0] == 1;
        break;
    case TB_PKT_MIC_CONTROL:
        {
            int enabled;
            if (!extract_json_bool_field(payload, len, "\"enabled\"", &enabled)) break;
            if (enabled != a->mic_requested) {
                a->mic_requested = enabled;
                fprintf(stderr, "[mic] sender %s the microphone\n", enabled ? "requested" : "released");
            }
        }
        break;
    case TB_PKT_HEARTBEAT:
        break;
    case TB_PKT_TEST_DATA:
        /* Performance test data; discard */
        break;
    case TB_PKT_TEARDOWN:
        {
            char reason[32];
            reason[0] = '\0';
            extract_json_string_field(payload, len, "\"reason\"", reason, sizeof(reason));
            snprintf(a->stop_reason_key, sizeof(a->stop_reason_key), "%s", tb_stop_reason_key(reason));
            fprintf(stderr, "[main] teardown requested by sender (reason=%s)\n", reason[0] ? reason : "none");
            tb_copy_i18n(a->status_text, sizeof(a->status_text), a->stop_reason_key);
            a->close_requested = 1;
        }
        break;
    default:
        fprintf(stderr, "[main] unknown pkt type=0x%02x\n", type);
        break;
    }
}

/* The reader owns video assembly and the next speaker probe. The SDL thread
 * owns windows, permissions and device lifecycle. Only PCM crosses into the
 * device callback, through the speaker ring. */
static void on_sliced_video(uint8_t type, const uint8_t *payload, size_t len, void *ctx) {
    struct app *a = ctx;
    if (type != TB_PKT_FRAME && type != TB_PKT_PARAM_SETS) { a->invalid_slice = 1; return; }
    int result = tb_video_submit(a->video, type, payload, len, a->video_stamp);
    if (result < 0) a->invalid_slice = 1;
    if (result > 0 && a->reader_can_request_keyframe) {
        uint64_t now = now_ms();
        if (!a->last_keyframe_request_ms || now - a->last_keyframe_request_ms >= 200) {
            uint8_t request[] = {0, 0, 0, 1, TB_PKT_REQUEST_KEYFRAME};
            tb_return_send(a->outgoing, request, sizeof(request));
            a->last_keyframe_request_ms = now;
        }
    }
    if (type == TB_PKT_FRAME) a->video_stamp = 0;
}

static int on_stream_packet(uint8_t type, const uint8_t *payload, size_t len, void *ctx) {
    struct app *a = ctx;
    switch (type) {
    case TB_PKT_HELLO_RECEIVER:
        a->reader_can_request_keyframe = 0;
        (void)extract_json_bool_field(payload, len, "\"supportsKeyframeRequest\"", &a->reader_can_request_keyframe);
        a->reader_probes = 0;
        (void)extract_json_bool_field(payload, len, "\"supportsProbes\"", &a->reader_probes);
        return 0;
    case TB_PKT_PROBE:
        if (!a->reader_probes) return 1;
        if (len == 5 && (payload[0] == TB_PKT_FRAME || payload[0] == TB_PKT_AUDIO_FRAME)) {
            uint32_t be;
            memcpy(&be, payload + 1, 4);
            if (payload[0] == TB_PKT_FRAME) a->video_stamp = ntohl(be);
            else a->next_audio_stamp = ntohl(be);
            return 1;
        }
        return 0;
    case TB_PKT_VIDEO_SLICE:
        if (!len || len > IDS_VIDEO_SLICE_SIZE ||
            tb_parser_feed(&a->video_slices, payload, len) < 0) return -1;
        return a->invalid_slice ? -1 : 1;
    case TB_PKT_FRAME:
    case TB_PKT_PARAM_SETS:
        on_sliced_video(type, payload, len, a);
        return a->invalid_slice ? -1 : 1;
    case TB_PKT_SEQUENCED_AUDIO:
    case TB_PKT_AUDIO_FRAME:
        if (!a->monitor_only && len && len % 4 == 0) {
            if (type == TB_PKT_SEQUENCED_AUDIO && len <= 4) return -1;
            pthread_mutex_lock(&a->speaker_lock);
            if (type == TB_PKT_SEQUENCED_AUDIO) {
                uint32_t be;
                memcpy(&be, payload, 4);
                uint32_t seq = ntohl(be);
                if (a->have_audio_sequence && seq != a->audio_sequence + 1u) {
                    a->speaker.discarded += a->speaker.count;
                    ids_playout_drop(&a->speaker, a->speaker.count);
                    a->speaker.primed = false;
                    a->audio_stamp = 0;
                }
                a->audio_sequence = seq;
                a->have_audio_sequence = 1;
                payload += 4;
                len -= 4;
            }
            if (a->next_audio_stamp) {
                a->audio_sample = a->audio_written;
                a->audio_stamp = a->next_audio_stamp;
                a->next_audio_stamp = 0;
            }
            a->audio_written += len / 4;
            ids_playout_write(&a->speaker, payload, len / 4);
            pthread_mutex_unlock(&a->speaker_lock);
            atomic_store(&a->speaker_requested, true);
        }
        return 1;
    case TB_PKT_HEARTBEAT:
    case TB_PKT_TEST_DATA:
        return 1;
    default:
        return 0;
    }
}

static void write_be32(uint8_t *dst, uint32_t value) {
    dst[0] = (uint8_t)((value >> 24) & 0xff);
    dst[1] = (uint8_t)((value >> 16) & 0xff);
    dst[2] = (uint8_t)((value >> 8) & 0xff);
    dst[3] = (uint8_t)(value & 0xff);
}

static int tb_receiver_client_on_thunderbolt(int fd, const char *thunderbolt_ip) {
    struct sockaddr_in local, peer;
    socklen_t local_size = sizeof(local), peer_size = sizeof(peer);
    char host[INET_ADDRSTRLEN];
    return getsockname(fd, (struct sockaddr *)&local, &local_size) == 0 &&
           getpeername(fd, (struct sockaddr *)&peer, &peer_size) == 0 &&
           local.sin_family == AF_INET && peer.sin_family == AF_INET &&
           IN_LINKLOCAL(ntohl(peer.sin_addr.s_addr)) &&
           inet_ntop(AF_INET, &local.sin_addr, host, sizeof(host)) &&
           strcmp(host, thunderbolt_ip) == 0;
}

static void tb_receiver_send_keyboard_packet(struct app *a, uint8_t action,
                                             uint16_t key, uint8_t modifiers) {
    if (a->client_fd < 0 || a->close_requested) return;
    uint8_t packet[12];
    uint32_t stamp = a->probes_enabled ? ids_probe_start(&a->keyboard_latency, (uint32_t)now_ms()) : 0;
    size_t size = ids_keyboard_packet(packet, action, (uint8_t)key, modifiers, stamp);
    if (tb_return_send(a->outgoing, packet, size) < 0) a->close_requested = 1;
}

static uint8_t tb_receiver_keyboard_modifiers(CGEventFlags flags) {
    return ((flags & kCGEventFlagMaskShift) ? 1 : 0) |
           ((flags & kCGEventFlagMaskControl) ? 2 : 0) |
           ((flags & kCGEventFlagMaskAlternate) ? 4 : 0) |
           ((flags & kCGEventFlagMaskCommand) ? 8 : 0) |
           ((flags & kCGEventFlagMaskAlphaShift) ? 16 : 0);
}

/* Keys go to the sender only while the user looks at the shared screen: the
 * receiver is the frontmost app and its window is on the visible Space.
 * Clicking another app with the mouse hands the keyboard back to this Mac. */
static int tb_receiver_keyboard_tap_should_forward(struct app *a) {
    return a->keyboard_capture_active && tb_receiver_app_is_active() &&
           tb_disp_window_on_active_space(a->disp);
}

static void tb_receiver_keyboard_release_all(struct app *a) {
    if (!a->keyboard_tap_forwarding) return;
    a->keyboard_tap_forwarding = 0;
    tb_receiver_send_keyboard_packet(a, IDS_KEY_RELEASE_ALL, 0, 0);
}

static CGEventRef tb_receiver_keyboard_tap_callback(CGEventTapProxy proxy,
                                                    CGEventType type,
                                                    CGEventRef event,
                                                    void *user_info) {
    (void)proxy;
    struct app *a = (struct app *)user_info;
    if (!a) return event;
    if (type == kCGEventTapDisabledByTimeout || type == kCGEventTapDisabledByUserInput) {
        tb_receiver_keyboard_release_all(a);
        if (a->keyboard_tap) CGEventTapEnable(a->keyboard_tap, true);
        return event;
    }
    if (!tb_receiver_keyboard_tap_should_forward(a)) {
        tb_receiver_keyboard_release_all(a);
        return event;
    }
    a->keyboard_tap_forwarding = 1;

    const CGEventFlags flags = CGEventGetFlags(event);
    const uint8_t modifiers = tb_receiver_keyboard_modifiers(flags);

    if (type == NX_SYSDEFINED) {
        int media_key = 0, media_down = 0;
        if (!tb_media_key_from_event(event, &media_key, &media_down) ||
            media_key < 0 || media_key > 127) {
            return event;
        }
        tb_receiver_send_keyboard_packet(a, media_down ? IDS_MEDIA_DOWN : IDS_MEDIA_UP, (uint16_t)media_key, modifiers);
        return NULL;
    }

    const uint16_t key = (uint16_t)CGEventGetIntegerValueField(event, kCGKeyboardEventKeycode);

    const int repeat = CGEventGetIntegerValueField(event, kCGKeyboardEventAutorepeat) != 0;
    struct tb_key_actions actions = tb_key_actions(type, key, flags, repeat);
    if (!actions.count) return event;
    tb_receiver_send_keyboard_packet(a, actions.first, key, modifiers);
    if (actions.count == 2) tb_receiver_send_keyboard_packet(a, actions.second, key, modifiers);
    /* Swallow the key so this Mac does not run the shortcut as well. */
    return NULL;
}

static void tb_receiver_stop_keyboard_tap(struct app *a) {
    if (a->keyboard_tap_source) {
        CFRunLoopRemoveSource(CFRunLoopGetCurrent(), a->keyboard_tap_source, kCFRunLoopCommonModes);
        CFRelease(a->keyboard_tap_source);
        a->keyboard_tap_source = NULL;
    }
    if (a->keyboard_tap) {
        CFMachPortInvalidate(a->keyboard_tap);
        CFRelease(a->keyboard_tap);
        a->keyboard_tap = NULL;
    }
    a->keyboard_tap_forwarding = 0;
}

/* Swallowing events needs Accessibility. Without it the SDL window still
 * forwards ordinary keys, but this Mac keeps its own system shortcuts. */
static void tb_receiver_start_keyboard_tap(struct app *a) {
    if (a->keyboard_tap) return;
    if (a->last_accessibility_trusted != 1) {
        static int asked = 0;
        if (!asked) {
            asked = 1;
            const void *keys[] = { kAXTrustedCheckOptionPrompt };
            const void *values[] = { kCFBooleanTrue };
            CFDictionaryRef options = CFDictionaryCreate(
                NULL, keys, values, 1,
                &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
            (void)AXIsProcessTrustedWithOptions(options);
            CFRelease(options);
            fprintf(stderr, "[input] external keyboard shortcuts need Accessibility access\n");
        }
        return;
    }
    const CGEventMask mask = CGEventMaskBit(kCGEventKeyDown) |
                             CGEventMaskBit(kCGEventKeyUp) |
                             CGEventMaskBit(kCGEventFlagsChanged) |
                             CGEventMaskBit(NX_SYSDEFINED);
    a->keyboard_tap = CGEventTapCreate(kCGHIDEventTap, kCGHeadInsertEventTap,
                                       kCGEventTapOptionDefault, mask,
                                       tb_receiver_keyboard_tap_callback, a);
    if (!a->keyboard_tap) {
        fprintf(stderr, "[input] keyboard event tap unavailable; using the window's key events\n");
        return;
    }
    a->keyboard_tap_source = CFMachPortCreateRunLoopSource(NULL, a->keyboard_tap, 0);
    if (!a->keyboard_tap_source) {
        tb_receiver_stop_keyboard_tap(a);
        return;
    }
    CFRunLoopAddSource(CFRunLoopGetCurrent(), a->keyboard_tap_source, kCFRunLoopCommonModes);
    CGEventTapEnable(a->keyboard_tap, true);
    fprintf(stderr, "[input] external keyboard tap enabled; system shortcuts go to the sender\n");
}

static void tb_receiver_update_keyboard_capture(struct app *a) {
    const int active = !a->monitor_only && a->client_on_thunderbolt && a->have_video_frame &&
                       a->client_fd >= 0 && strcmp(a->input_control_mode, "keyboardOnly") == 0 &&
                       tb_status_menu_shares_keyboard();
    if (active == a->keyboard_capture_active) {
        if (!active) return;
        /* Pick up an Accessibility grant made while sharing was on. */
        const uint64_t now = now_ms();
        if (!a->keyboard_tap && now - a->last_keyboard_access_check_ms >= 1000) {
            a->last_keyboard_access_check_ms = now;
            tb_receiver_start_keyboard_tap(a);
            if (a->keyboard_tap) tb_disp_set_keyboard_capture_active(a->disp, 0);
        }
        /* Release held keys when the user clicks away from the shared screen. */
        if (a->keyboard_tap_forwarding && !tb_receiver_keyboard_tap_should_forward(a)) {
            tb_receiver_keyboard_release_all(a);
        }
        return;
    }
    a->keyboard_capture_active = active;
    if (active) {
        tb_receiver_start_keyboard_tap(a);
    } else {
        tb_receiver_stop_keyboard_tap(a);
    }
    /* The window's own key events are the fallback when the tap is missing. */
    tb_disp_set_keyboard_capture_active(a->disp, active && !a->keyboard_tap);
    fprintf(stderr, "[input] external keyboard sharing %s (%s)\n",
            active ? "enabled" : "disabled",
            a->keyboard_tap ? "event tap" : "window keys");
    if (!active && a->client_fd >= 0) {
        tb_receiver_send_keyboard_packet(a, IDS_KEY_RELEASE_ALL, 0, 0);
    }
}

static void tb_receiver_flush_keyboard(struct app *a) {
    if (!a->keyboard_capture_active || a->close_requested) return;
    struct tb_input_event input;
    while (tb_disp_pop_input_event(a->disp, &input)) {
        uint8_t action;
        switch (input.kind) {
        case TB_INPUT_EVENT_KEY_UP: action = IDS_KEY_UP; break;
        case TB_INPUT_EVENT_KEY_DOWN: action = input.key_repeat ? IDS_KEY_REPEAT : IDS_KEY_DOWN; break;
        case TB_INPUT_EVENT_DEACTIVATE_CONTROL: action = IDS_KEY_RELEASE_ALL; break;
        default: continue;
        }
        tb_receiver_send_keyboard_packet(a, action, input.key_code, input.key_modifiers);
    }
}

/* Report Night Shift / True Tone back to the sender when they change, so its
 * menu reflects the panel's real state rather than only what it last asked for. */
static void tb_receiver_send_display_tweaks_if_changed(struct app *a) {
    if (a->client_fd < 0) return;

    const int night = tb_night_shift_supported() ? tb_night_shift_enabled() : 0;
    const int tone  = tb_true_tone_supported() ? tb_true_tone_enabled() : 0;
    if (night == a->reported_night_shift && tone == a->reported_true_tone) return;

    a->reported_night_shift = night;
    a->reported_true_tone = tone;

    char json[192];
    int len = snprintf(json, sizeof(json),
                       "{\"nightShift\":%s,\"trueTone\":%s}",
                       night ? "true" : "false",
                       tone ? "true" : "false");
    if (len <= 0 || (size_t)len >= sizeof(json)) return;

    uint8_t pkt[4 + 1 + sizeof(json)];
    write_be32(pkt, (uint32_t)(1 + len));
    pkt[4] = TB_PKT_DISPLAY_TWEAKS;
    memcpy(pkt + 5, json, (size_t)len);
    (void)tb_return_send(a->outgoing, pkt, 5 + (size_t)len);
}

static void send_receiver_info(struct app *a) {
    struct tb_display_info info;
    if (tb_disp_get_info(a->disp, &info) < 0) return;

    struct tb_receiver_profile profile;
    if (tb_receiver_profile_from_dimensions(info.logical_w, info.logical_h,
                                            info.active_w, info.active_h,
                                            &profile) < 0) {
        return;
    }

    char escaped_name[256];
    size_t out = 0;
    for (size_t i = 0; info.name[i] != '\0' && out + 2 < sizeof(escaped_name); i++) {
        unsigned char c = (unsigned char)info.name[i];
        if (c == '"' || c == '\\') {
            escaped_name[out++] = '\\';
            escaped_name[out++] = (char)c;
        } else if (c >= 0x20) {
            escaped_name[out++] = (char)c;
        }
    }
    escaped_name[out] = '\0';

    char json[1024];
    int json_len = snprintf(
        json,
        sizeof(json),
        "{\"receiverName\":\"%s\",\"panelWidth\":%u,\"panelHeight\":%u,"
        "\"modeWidth\":%u,\"modeHeight\":%u,\"refreshRate\":60,"
        "\"hiDPI\":%s,\"captureWidth\":%u,\"captureHeight\":%u,"
        "\"supportsHEVCDecode\":%s,\"supportsHEVCSoftwareDecode\":%s,\"supportsRawNV12\":true,\"supportsAudio\":%s,\"inputMonitoringTrusted\":%s,\"accessibilityTrusted\":%s,"
        "\"supportsNightShift\":%s,\"supportsTrueTone\":%s,\"supportsKeyboard\":%s,"
        "\"supportsCursorImage\":true,\"supportsVideoSlices\":true,\"supportsSequencedAudio\":true,\"supportsProbes\":true,\"supportsMicrophone\":%s,\"supportsCamera\":%s}",
        escaped_name,
        profile.panel_w,
        profile.panel_h,
        profile.mode_w,
        profile.mode_h,
        profile.hi_dpi ? "true" : "false",
        profile.capture_w,
        profile.capture_h,
        tb_dec_supports_hevc_hwdecode() ? "true" : "false",
        tb_dec_supports_hevc_softwaredecode() ? "true" : "false",
        a->monitor_only ? "false" : "true",
        !a->monitor_only && a->last_input_monitoring_trusted == 1 ? "true" : "false",
        !a->monitor_only && a->last_accessibility_trusted == 1 ? "true" : "false",
        !a->monitor_only && tb_night_shift_supported() ? "true" : "false",
        !a->monitor_only && tb_true_tone_supported() ? "true" : "false",
        !a->monitor_only && a->client_on_thunderbolt ? "true" : "false",
        a->monitor_only ? "false" : "true",
        !a->monitor_only && a->client_on_thunderbolt ? "true" : "false");
    if (json_len <= 0 || (size_t)json_len >= sizeof(json)) return;

    const size_t packet_len = 4 + 1 + (size_t)json_len;
    uint8_t *pkt = (uint8_t *)calloc(1, packet_len);
    if (!pkt) return;

    write_be32(pkt, (uint32_t)(1 + json_len));
    pkt[4] = TB_PKT_DISPLAY_PROFILE;
    memcpy(pkt + 5, json, (size_t)json_len);

    if (tb_return_send(a->outgoing, pkt, packet_len) == 0) {
        fprintf(stderr,
                "[main] sent display profile: panel=%ux%u mode=%ux%u hidpi=%d name=%s\n",
                profile.panel_w, profile.panel_h, profile.mode_w, profile.mode_h,
                profile.hi_dpi, info.name);
    }
    free(pkt);
}

static void close_client(struct app *a) {
    tb_reader_stop(a->reader);
    a->reader = NULL;
    a->invalid_slice = a->reader_probes = a->have_audio_sequence = 0;
    a->last_keyframe_request_ms = 0;
    a->reader_can_request_keyframe = 0;
    atomic_store(&a->speaker_requested, false);
    tb_mic_close(a);
    tb_audio_close_for_idle(a);
    a->audio_written = a->audio_sample = 0;
    a->video_stamp = a->next_cursor_stamp = a->cursor_stamp = a->next_audio_stamp = a->audio_stamp = 0;
    a->keyboard_latency = (struct ids_latency){0};
    a->probes_enabled = 0;
    tb_status_menu_set_camera_available(0);
    tb_camera_set_link(NULL);
    a->camera_requested = 0;
    tb_return_stop(a->outgoing);
    a->outgoing = NULL;
    if (a->client_fd >= 0) close(a->client_fd);
    a->client_fd = -1;
    a->client_on_thunderbolt = 0;
    tb_receiver_update_keyboard_capture(a);
    a->session_active = 0;
    a->close_requested = 0;
    a->have_video_frame = 0;
    snprintf(a->input_control_mode, sizeof(a->input_control_mode), "off");
    SDL_EnableScreenSaver();
    tb_disp_set_connection_state(a->disp, 0);
    tb_disp_set_cursor(a->disp, 0, 0, 1, 1, 0, 0, 0);
    tb_refresh_idle_localized_strings(a);
    if (a->stop_reason_key[0] != '\0') {
        /* Keep saying why the picture went away until the next sender. */
        tb_copy_i18n(a->status_text, sizeof(a->status_text), a->stop_reason_key);
        a->stop_reason_key[0] = '\0';
    }
    tb_parser_free(&a->video_slices);
    tb_video_reset(a->video);   /* fresh decoder for next session */
    a->mic_requested = 0;
    tb_disp_set_cursor_image(a->disp, NULL, 0, 0, 0, 0, 0);
    fprintf(stderr, "[main] client disconnected\n");
}

/* Build the display string for the host/IP line of the status screen.
 * have_ip: non-zero if ip_fallback is a real IP, zero if no IP is available.
 * Called once at startup (and when the IP changes) to cache the result in
 * a.display_host — do NOT call gethostname() in the render loop. */
static void build_display_host(char *buf, size_t bufsz, const char *ip_fallback, int have_ip) {
    if (!buf || bufsz == 0) return;
    char host[96] = {0};
    if (gethostname(host, sizeof(host)) == 0 && host[0] != '\0' && strcmp(host, "localhost") != 0) {
        char short_host[96] = {0};
        size_t i = 0;
        for (; host[i] != '\0' && host[i] != '.' && i + 1 < sizeof(short_host); i++) {
            short_host[i] = host[i];
        }
        short_host[i] = '\0';
        if (short_host[0] != '\0') {
            if (have_ip && ip_fallback && ip_fallback[0] != '\0') {
                snprintf(buf, bufsz, "%s (%s)", short_host, ip_fallback);
            } else {
                snprintf(buf, bufsz, "%s", short_host);
            }
            return;
        }
    }
    snprintf(buf, bufsz, "%s", (have_ip && ip_fallback && ip_fallback[0] != '\0')
             ? ip_fallback : tb_i18n_get("receiver.network.not_detected"));
}

/* ---- Main ------------------------------------------------------------ */

int main(int argc, char **argv) {
    int fullscreen = 1;
    int monitor_only = 0;
    for (int i = 1; i < argc; i++) {
        if (strcmp(argv[i], "--permission-status") == 0) {
            printf(
                "TB_PERMISSION_STATUS:screen_recording=0:accessibility=%d:input_monitoring=%d\n",
                tb_receiver_accessibility_trusted(),
                tb_receiver_input_monitoring_trusted()
            );
            return 0;
        }
        if (strcmp(argv[i], "--windowed") == 0) fullscreen = 0;
        if (strcmp(argv[i], "--monitor-only") == 0) monitor_only = 1;
    }

    char startup_language_pref[8];
    tb_receiver_load_language_preference(startup_language_pref, sizeof(startup_language_pref));
    if (strcmp(startup_language_pref, "auto") != 0) {
        tb_i18n_set_runtime_language(startup_language_pref);
    }
    (void)tb_i18n_init();

    signal(SIGINT,  on_sigint);
    signal(SIGTERM, on_sigint);
    signal(SIGPIPE, SIG_IGN);

    char tb_ip[64] = {0};
    char usb_ip[64] = {0};
    char net_ip[64] = {0};
    char ethernet_ip[64] = {0};
    char wifi_ip[64] = {0};
    if (tb_net_get_tb_ip(tb_ip, sizeof(tb_ip)) == 0) {
        printf("TBReceiver: Thunderbolt Bridge IP = %s\n", tb_ip);
    } else {
        printf("TBReceiver: warning, no bridge IP detected (169.254.x.x)\n");
    }
    if (tb_net_get_link_local_ip(usb_ip, sizeof(usb_ip)) == 0) {
        printf("TBReceiver: Direct USB-NCM IP = %s\n", usb_ip);
    } else {
        printf("TBReceiver: warning, no direct USB-NCM/link-local IP detected\n");
    }
    if (tb_net_get_lan_ip(net_ip, sizeof(net_ip)) == 0) {
        printf("TBReceiver: Local network IP = %s\n", net_ip);
    } else {
        printf("TBReceiver: warning, no LAN IP detected (RFC1918 IPv4)\n");
    }
    if (tb_net_get_ethernet_ip(ethernet_ip, sizeof(ethernet_ip)) == 0) {
        printf("TBReceiver: Ethernet IP = %s\n", ethernet_ip);
    }
    if (tb_net_get_wifi_ip(wifi_ip, sizeof(wifi_ip)) == 0) {
        printf("TBReceiver: Wi-Fi IP = %s\n", wifi_ip);
    }
    printf("TBReceiver: listening on TCP port %d\n", TB_PORT);

    struct app a;
    memset(&a, 0, sizeof(a));
    a.speaker = ids_playout_init(a.audio_buf, AUDIO_BUF_CAP / 4, 4);
    a.monitor_only = monitor_only;
    a.server_fd = -1;
    a.client_fd = -1;
    if (tb_receiver_load_or_create_id(a.receiver_id, sizeof(a.receiver_id),
                                     CFSTR("com.mattiaippoliti.idisplay.receiver")) == 0) {
        fprintf(stderr, "[identity] receiver ID ready\n");
    } else {
        fprintf(stderr, "[identity] unable to persist receiver ID; using Bonjour name fallback\n");
    }
    {
        char host[96] = {0};
        if (gethostname(host, sizeof(host)) != 0 || host[0] == '\0') {
            snprintf(host, sizeof(host), "%s", "Receiver");
        }
        snprintf(a.bonjour_name, sizeof(a.bonjour_name), TB_BONJOUR_PREFIX " %s", host);
    }
    snprintf(a.tb_ip_text, sizeof(a.tb_ip_text), "%s", tb_ip);
    snprintf(a.usb_ip_text, sizeof(a.usb_ip_text), "%s", usb_ip);
    snprintf(a.net_ip_text, sizeof(a.net_ip_text), "%s", net_ip);
    snprintf(a.ethernet_ip_text, sizeof(a.ethernet_ip_text), "%s", ethernet_ip);
    snprintf(a.wifi_ip_text, sizeof(a.wifi_ip_text), "%s", wifi_ip);
    snprintf(a.ip_text, sizeof(a.ip_text), "%s",
             tb_ip[0] ? tb_ip
                      : (usb_ip[0] ? usb_ip
                                   : (net_ip[0] ? net_ip : tb_i18n_get("receiver.network.not_detected"))));
    snprintf(a.language_pref, sizeof(a.language_pref), "%s", startup_language_pref);
    snprintf(a.input_control_mode, sizeof(a.input_control_mode), "%s", "off");
    a.last_input_monitoring_trusted = -1;
    a.last_accessibility_trusted = -1;
    tb_refresh_idle_localized_strings(&a);
    build_display_host(a.display_host, sizeof(a.display_host), a.ip_text,
                       tb_ip[0] || usb_ip[0] || net_ip[0]);
    tb_receiver_apply_language_preference(&a);


    a.disp = tb_disp_create(fullscreen);
    if (!a.disp) { fprintf(stderr, "tb_disp_create failed\n"); return 1; }

    /* SDL starts with screen-saver inhibition enabled. A Receiver that has not
     * accepted a client yet never reaches close_client(), so release the
     * assertion immediately while it is waiting for its first session. */
    SDL_EnableScreenSaver();
    fprintf(stderr, "[main] display sleep enabled while receiver is idle\n");

    struct tb_display_info boot_info;
    if (tb_disp_get_info(a.disp, &boot_info) == 0) {
        snprintf(a.panel_text, sizeof(a.panel_text), "%u x %u px (%s)",
                 boot_info.active_w, boot_info.active_h, boot_info.name);
    } else {
        tb_copy_i18n(a.panel_text, sizeof(a.panel_text), "receiver.panel.default");
    }
    bonjour_update(&a, TB_PORT);

    a.video = tb_video_create();
    if (!a.video) { tb_disp_destroy(a.disp); return 1; }

    pthread_mutex_init(&a.speaker_lock, NULL);
    atomic_init(&a.speaker_requested, false);
    tb_parser_init(&a.video_slices, on_sliced_video, &a);

    a.server_fd = tb_net_listen(TB_PORT);
    if (a.server_fd < 0) { fprintf(stderr, "tb_net_listen failed\n"); return 1; }

    a.last_fps_tick_ms = now_ms();
    a.last_ip_check_ms = 0;

    while (!g_term) {
        unsigned int disp_actions = tb_disp_poll_actions(a.disp);
        /* Send sampled keys before decoding or presenting another video frame. */
        tb_receiver_update_keyboard_capture(&a);
        tb_receiver_flush_keyboard(&a);
        tb_mic_update(&a);
        tb_camera_set_link(a.camera_requested && a.have_video_frame && tb_status_menu_shares_camera()
                           ? a.outgoing : NULL);
        int socket_activity = 0;
        for (int i = 0; i < 32; ++i) {
            if (CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.0, true) != kCFRunLoopRunHandledSource) break;
        }
        if (disp_actions & TB_DISP_ACTION_QUIT) break;
        if ((disp_actions & TB_DISP_ACTION_CYCLE_LANGUAGE) && a.client_fd < 0) {
            tb_receiver_cycle_language_preference(&a);
        }

        uint64_t t = now_ms();

        if (a.client_fd < 0 && t - a.last_ip_check_ms >= 1000) {
            char refreshed_tb_ip[64] = {0};
            char refreshed_usb_ip[64] = {0};
            char refreshed_net_ip[64] = {0};
            char refreshed_ethernet_ip[64] = {0};
            char refreshed_wifi_ip[64] = {0};
            a.last_ip_check_ms = t;
            (void)tb_net_get_tb_ip(refreshed_tb_ip, sizeof(refreshed_tb_ip));
            (void)tb_net_get_link_local_ip(refreshed_usb_ip, sizeof(refreshed_usb_ip));
            (void)tb_net_get_lan_ip(refreshed_net_ip, sizeof(refreshed_net_ip));
            (void)tb_net_get_ethernet_ip(refreshed_ethernet_ip, sizeof(refreshed_ethernet_ip));
            (void)tb_net_get_wifi_ip(refreshed_wifi_ip, sizeof(refreshed_wifi_ip));

            const int have_refreshed_ip =
                refreshed_tb_ip[0] || refreshed_usb_ip[0] || refreshed_net_ip[0];
            const char *preferred_ip = refreshed_tb_ip[0] ? refreshed_tb_ip
                                     : (refreshed_usb_ip[0] ? refreshed_usb_ip
                                      : (refreshed_net_ip[0] ? refreshed_net_ip
                                      : tb_i18n_get("receiver.network.not_detected")));
            if (strcmp(a.tb_ip_text, refreshed_tb_ip) != 0 ||
                strcmp(a.usb_ip_text, refreshed_usb_ip) != 0 ||
                strcmp(a.net_ip_text, refreshed_net_ip) != 0 ||
                strcmp(a.ethernet_ip_text, refreshed_ethernet_ip) != 0 ||
                strcmp(a.wifi_ip_text, refreshed_wifi_ip) != 0 ||
                strcmp(a.ip_text, preferred_ip) != 0) {
                snprintf(a.tb_ip_text, sizeof(a.tb_ip_text), "%s", refreshed_tb_ip);
                snprintf(a.usb_ip_text, sizeof(a.usb_ip_text), "%s", refreshed_usb_ip);
                snprintf(a.net_ip_text, sizeof(a.net_ip_text), "%s", refreshed_net_ip);
                snprintf(a.ethernet_ip_text, sizeof(a.ethernet_ip_text), "%s", refreshed_ethernet_ip);
                snprintf(a.wifi_ip_text, sizeof(a.wifi_ip_text), "%s", refreshed_wifi_ip);
                snprintf(a.ip_text, sizeof(a.ip_text), "%s", preferred_ip);
                build_display_host(a.display_host, sizeof(a.display_host), preferred_ip, have_refreshed_ip);
                if (refreshed_tb_ip[0] != '\0') {
                    fprintf(stderr, "[main] Thunderbolt Bridge IP = %s\n", refreshed_tb_ip);
                }
                if (refreshed_usb_ip[0] != '\0') {
                    fprintf(stderr, "[main] Direct USB-NCM IP = %s\n", refreshed_usb_ip);
                }
                if (refreshed_net_ip[0] != '\0') {
                    fprintf(stderr, "[main] Local network IP = %s\n", refreshed_net_ip);
                }
                if (refreshed_ethernet_ip[0] != '\0') {
                    fprintf(stderr, "[main] Ethernet IP = %s\n", refreshed_ethernet_ip);
                }
                if (refreshed_wifi_ip[0] != '\0') {
                    fprintf(stderr, "[main] Wi-Fi IP = %s\n", refreshed_wifi_ip);
                }
                bonjour_update(&a, TB_PORT);
            }
        }

        /* Accept new client */
        if (a.client_fd < 0) {
            int c = tb_net_accept(a.server_fd);
            if (c >= 0) {
                a.outgoing = tb_return_start(c);
                if (!a.outgoing) { close(c); continue; }
                a.client_fd = c;
                a.client_on_thunderbolt = tb_receiver_client_on_thunderbolt(c, a.tb_ip_text);
                tb_status_menu_set_camera_available(!a.monitor_only && a.client_on_thunderbolt);
                a.have_video_frame = 0;
                a.session_active = 0;
                a.reported_night_shift = -1;   /* force one report per session */
                a.reported_true_tone = -1;
                a.last_recv_ms = t;
                SDL_DisableScreenSaver();
                fprintf(stderr, "[main] client connected\n");
                a.reader = tb_reader_start(c, on_stream_packet, &a);
                if (!a.reader) { close_client(&a); continue; }
                send_receiver_info(&a);
            }
        } else {
            int drain_result;
            const uint64_t deadline = now_ms() + 2;
            do {
                drain_result = tb_reader_service(a.reader, on_packet);
                if (drain_result > 0) socket_activity = 1;
            } while (drain_result > 0 && !a.close_requested && now_ms() < deadline);
            if (drain_result < 0) {
                if (!a.close_requested) {
                    snprintf(a.stop_reason_key, sizeof(a.stop_reason_key), "%s", TB_STOP_KEY_CONNECTION_LOST);
                }
                close_client(&a);
            } else {
                if (socket_activity) a.last_recv_ms = now_ms();
                if (a.close_requested) {
                    close_client(&a);
                } else {
                    const uint64_t watchdog_now_ms = now_ms();
                    uint64_t idle_ms = 0;
                    enum tb_idle_watchdog_result watchdog_result =
                        tb_idle_watchdog_check(watchdog_now_ms,
                                               &a.last_recv_ms,
                                               TB_SENDER_IDLE_TIMEOUT_MS,
                                               &idle_ms);
                    if (watchdog_result == TB_IDLE_WATCHDOG_CLOCK_REWOUND) {
                        fprintf(stderr,
                                "[main] monotonic clock moved backwards; "
                                "rebasing sender idle watchdog\n");
                    } else if (watchdog_result == TB_IDLE_WATCHDOG_EXPIRED) {
                        /* The sender streams frames continuously and heartbeats
                         * every 2s. Total silence means it died without a FIN
                         * (crash, pulled cable, force sleep). Without this reap,
                         * the dead fd is held forever and — because the receiver
                         * is single-client — every future connect is locked out
                         * until the app is restarted. */
                        fprintf(stderr,
                                "[main] no data from sender for %llu ms; closing stale session\n",
                                (unsigned long long)idle_ms);
                        snprintf(a.stop_reason_key, sizeof(a.stop_reason_key), "%s", TB_STOP_KEY_CONNECTION_LOST);
                        close_client(&a);
                    }
                }
            }
        }

        if (a.client_fd >= 0) {
            if (!a.audio_device && atomic_load(&a.speaker_requested) && tb_audio_open_for_frame(&a))
                SDL_PauseAudioDevice(a.audio_device, 0);
            uint64_t before_present = a.frames;
            present_pending_frame(&a);
            if (tb_disp_present_cursor(a.disp) || before_present != a.frames) {
                acknowledge(&a, TB_PKT_CURSOR, a.cursor_stamp);
                a.cursor_stamp = 0;
            }
        }

        if (!a.monitor_only && t - a.last_permissions_poll_ms >= 500) {
            a.last_permissions_poll_ms = t;
            tb_receiver_poll_permissions(&a);
        }

        /* Cheap enough to poll: two private-framework getters, twice a second. */
        if (!a.monitor_only && t - a.last_tweak_poll_ms >= 500) {
            a.last_tweak_poll_ms = t;
            tb_receiver_send_display_tweaks_if_changed(&a);
        }

        if (!a.have_video_frame) {
            tb_disp_render_status(a.disp, a.display_host, a.status_text, a.sender_text, a.panel_text,
                                  a.mode_text, a.language_text, a.permissions_text, a.session_active);
        }

        tb_receiver_update_keyboard_capture(&a);
        /* FPS log */
        if (t - a.last_fps_tick_ms >= 1000) {
            uint64_t df = a.frames - a.last_fps_count;
            a.last_fps_count   = a.frames;
            a.last_fps_tick_ms = t;
            uint64_t dd = a.decoded_frames - a.last_fps_decoded;
            uint64_t ds = a.skipped_frames - a.last_fps_skipped;
            a.last_fps_decoded = a.decoded_frames;
            a.last_fps_skipped = a.skipped_frames;
            if (ds > 0) {
                fprintf(stderr, "[main] %llu fps (decoded %llu, skipped %llu stale)\n",
                        (unsigned long long)df, (unsigned long long)dd,
                        (unsigned long long)ds);
            } else if (df > 0) {
                fprintf(stderr, "[main] %llu fps\n", (unsigned long long)df);
            }
        }

        /* Network activity wakes immediately. Bound the wait because SDL and
         * the main run loop also need servicing on this thread. */
        if (socket_activity == 0) {
            struct pollfd ready = {
                .fd = a.client_fd >= 0 ? a.client_fd : a.server_fd,
                .events = POLLIN
            };
            const int input_active = a.keyboard_capture_active;
            const int timeout_ms = a.client_fd >= 0 ? (input_active ? 1 : 4) : 16;
            if (a.reader) tb_reader_wait(a.reader, (unsigned)timeout_ms);
            else (void)poll(&ready, 1, timeout_ms);
        }
    }

    if (a.client_fd >= 0) close_client(&a);
    tb_receiver_stop_keyboard_tap(&a);
    if (a.server_fd >= 0) close(a.server_fd);
    bonjour_deinit(&a);
    pthread_mutex_destroy(&a.speaker_lock);
    tb_video_destroy(a.video);
    tb_audio_close_for_idle(&a);
    tb_disp_destroy(a.disp);
    fprintf(stderr, "[main] bye\n");
    return 0;
}
