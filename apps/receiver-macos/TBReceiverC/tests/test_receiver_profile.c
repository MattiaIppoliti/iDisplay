#include "../src/receiver_profile.h"

#include <stdio.h>
#include <string.h>

static int failures = 0;
static int checks = 0;

#define CHECK(condition, message) do {                                   \
    checks++;                                                              \
    if (!(condition)) {                                                    \
        failures++;                                                        \
        fprintf(stderr, "FAIL %s:%d: %s\n", __FILE__, __LINE__, message); \
    }                                                                      \
} while (0)

static void test_retina_5k(void) {
    struct tb_receiver_profile p;
    CHECK(tb_receiver_profile_from_dimensions(2560, 1440, 5120, 2880, &p) == 0,
          "5K profile builds");
    CHECK(p.hi_dpi, "5K panel is HiDPI");
    CHECK(p.mode_w == 2560 && p.mode_h == 1440, "5K uses logical mode");
    CHECK(p.capture_w == 5120 && p.capture_h == 2880, "5K capture uses native pixels");
}

static void test_retina_4k(void) {
    struct tb_receiver_profile p;
    CHECK(tb_receiver_profile_from_dimensions(2048, 1152, 4096, 2304, &p) == 0,
          "4K profile builds");
    CHECK(p.hi_dpi, "4K panel is HiDPI");
    CHECK(p.mode_w == 2048 && p.mode_h == 1152, "4K uses logical mode");
}

static void test_non_retina_1080p(void) {
    struct tb_receiver_profile p;
    CHECK(tb_receiver_profile_from_dimensions(1920, 1080, 1920, 1080, &p) == 0,
          "1080p profile builds");
    CHECK(!p.hi_dpi, "1080p panel is not HiDPI");
    CHECK(p.mode_w == 1920 && p.mode_h == 1080, "1080p uses native mode");
    CHECK(p.capture_w == 1920 && p.capture_h == 1080, "1080p capture uses native pixels");
}

static void test_invalid_panel(void) {
    struct tb_receiver_profile p;
    CHECK(tb_receiver_profile_from_dimensions(1920, 1080, 0, 1080, &p) < 0,
          "zero panel width is rejected");
    CHECK(tb_receiver_profile_from_dimensions(1920, 1080, 1920, 1080, NULL) < 0,
          "NULL output is rejected");
}

/* What a session offers follows from two facts: the --monitor-only flag and
 * whether the sender arrived over the Thunderbolt link. */
static void test_caps(void) {
    struct tb_receiver_caps c = tb_receiver_caps(false, true);
    CHECK(c.audio && c.microphone && c.display_tweaks && c.permissions && c.keyboard && c.camera,
          "a Thunderbolt session offers everything");

    c = tb_receiver_caps(false, false);
    CHECK(c.audio && c.display_tweaks && c.permissions,
          "a network session keeps audio, tweaks and permissions");
    CHECK(!c.keyboard && !c.camera && !c.microphone,
          "keyboard, camera and microphone need the Thunderbolt link");

    c = tb_receiver_caps(true, true);
    CHECK(!c.audio && !c.microphone && !c.display_tweaks && !c.permissions && !c.keyboard && !c.camera,
          "a monitor-only receiver offers video and nothing else");
}

static const struct tb_receiver_profile PANEL_5K = {
    .panel_w = 5120, .panel_h = 2880, .mode_w = 2560, .mode_h = 1440,
    .capture_w = 5120, .capture_h = 2880, .hi_dpi = 1,
};

static void test_profile_json_full_session(void) {
    const struct tb_receiver_host host = {
        .name = "iMac", .hevc_hardware = true, .hevc_software = true,
        .input_monitoring_trusted = true, .accessibility_trusted = false,
        .night_shift = true, .true_tone = false,
    };
    char json[1024];
    const char *expected =
        "{\"receiverName\":\"iMac\",\"panelWidth\":5120,\"panelHeight\":2880,"
        "\"modeWidth\":2560,\"modeHeight\":1440,\"refreshRate\":60,"
        "\"hiDPI\":true,\"captureWidth\":5120,\"captureHeight\":2880,"
        "\"supportsHEVCDecode\":true,\"supportsHEVCSoftwareDecode\":true,\"supportsRawNV12\":true,"
        "\"supportsAudio\":true,\"inputMonitoringTrusted\":true,\"accessibilityTrusted\":false,"
        "\"supportsNightShift\":true,\"supportsTrueTone\":false,\"supportsKeyboard\":true,"
        "\"supportsCursorImage\":true,\"supportsVideoSlices\":true,\"supportsSequencedAudio\":true,"
        "\"supportsProbes\":true,\"supportsMicrophone\":true,\"supportsCamera\":true}";
    int len = tb_receiver_profile_json(&PANEL_5K, &host, tb_receiver_caps(false, true), json, sizeof(json));
    CHECK(len == (int)strlen(expected), "full profile length");
    CHECK(len > 0 && strcmp(json, expected) == 0, "full profile bytes");
}

/* Monitor-only hides what the Mac could do: trusted permissions and a Night
 * Shift panel are reported as absent, so the sender offers no control for them. */
static void test_profile_json_monitor_only(void) {
    const struct tb_receiver_host host = {
        .name = "iMac", .hevc_hardware = false, .hevc_software = true,
        .input_monitoring_trusted = true, .accessibility_trusted = true,
        .night_shift = true, .true_tone = true,
    };
    const struct tb_receiver_profile panel = {
        .panel_w = 1920, .panel_h = 1080, .mode_w = 1920, .mode_h = 1080,
        .capture_w = 1920, .capture_h = 1080, .hi_dpi = 0,
    };
    char json[1024];
    const char *expected =
        "{\"receiverName\":\"iMac\",\"panelWidth\":1920,\"panelHeight\":1080,"
        "\"modeWidth\":1920,\"modeHeight\":1080,\"refreshRate\":60,"
        "\"hiDPI\":false,\"captureWidth\":1920,\"captureHeight\":1080,"
        "\"supportsHEVCDecode\":false,\"supportsHEVCSoftwareDecode\":true,\"supportsRawNV12\":true,"
        "\"supportsAudio\":false,\"inputMonitoringTrusted\":false,\"accessibilityTrusted\":false,"
        "\"supportsNightShift\":false,\"supportsTrueTone\":false,\"supportsKeyboard\":false,"
        "\"supportsCursorImage\":true,\"supportsVideoSlices\":true,\"supportsSequencedAudio\":true,"
        "\"supportsProbes\":true,\"supportsMicrophone\":false,\"supportsCamera\":false}";
    int len = tb_receiver_profile_json(&panel, &host, tb_receiver_caps(true, true), json, sizeof(json));
    CHECK(len > 0 && strcmp(json, expected) == 0, "monitor-only profile bytes");
}

static void test_profile_json_name_and_bounds(void) {
    struct tb_receiver_host host = { .name = "Tia's \"big\" \\ iMac\n" };
    char json[1024];
    int len = tb_receiver_profile_json(&PANEL_5K, &host, tb_receiver_caps(false, false), json, sizeof(json));
    CHECK(len > 0 && strstr(json, "{\"receiverName\":\"Tia's \\\"big\\\" \\\\ iMac\",") == json,
          "quotes and backslashes are escaped, control characters dropped");
    CHECK(strstr(json, "\"supportsKeyboard\":false,") && strstr(json, "\"supportsCamera\":false}") &&
          strstr(json, "\"supportsMicrophone\":false,"),
          "a network session reports no keyboard, no camera and no microphone");

    host.name = NULL;
    len = tb_receiver_profile_json(&PANEL_5K, &host, tb_receiver_caps(false, false), json, sizeof(json));
    CHECK(len > 0 && strstr(json, "{\"receiverName\":\"\",") == json, "a missing name is empty");

    char small[64];
    host.name = "iMac";
    CHECK(tb_receiver_profile_json(&PANEL_5K, &host, tb_receiver_caps(false, true), small, sizeof(small)) == -1,
          "a buffer too small for the profile is refused");
    CHECK(tb_receiver_profile_json(NULL, &host, tb_receiver_caps(false, true), json, sizeof(json)) == -1,
          "a missing panel is refused");
}

int main(void) {
    test_retina_5k();
    test_retina_4k();
    test_non_retina_1080p();
    test_invalid_panel();
    test_caps();
    test_profile_json_full_session();
    test_profile_json_monitor_only();
    test_profile_json_name_and_bounds();
    if (!failures) {
        printf("receiver profile tests: %d checks passed\n", checks);
        return 0;
    }
    fprintf(stderr, "receiver profile tests: %d/%d checks FAILED\n", failures, checks);
    return 1;
}
