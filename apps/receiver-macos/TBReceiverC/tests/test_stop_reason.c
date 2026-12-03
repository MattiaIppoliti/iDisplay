#include <stdio.h>
#include <string.h>
#include "stop_reason.h"

static int failures = 0;
static int checks = 0;

static void expect(const char *reason, const char *key) {
    checks++;
    const char *got = tb_stop_reason_key(reason);
    if (strcmp(got, key) != 0) {
        failures++;
        fprintf(stderr, "reason=%s: got %s, want %s\n", reason ? reason : "(null)", got, key);
    }
}

int main(void) {
    expect(NULL, TB_STOP_KEY_CLOSED_BY_SENDER);
    expect("", TB_STOP_KEY_CLOSED_BY_SENDER);
    expect("sender stopped", TB_STOP_KEY_CLOSED_BY_SENDER);
    expect("asleep", "receiver.stop.asleep");
    expect("stopped", "receiver.stop.stopped");
    expect("quit", "receiver.stop.quit");
    expect("capture_failed", "receiver.stop.capture_failed");
    printf("stop reason tests: %d checks, %d failures\n", checks, failures);
    return failures == 0 ? 0 : 1;
}
