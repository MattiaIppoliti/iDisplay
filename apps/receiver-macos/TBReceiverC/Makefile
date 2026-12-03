# TBReceiver pure-C build (macOS target).
#
# Prerequisites on the iMac (Intel) running OCLP macOS 14:
#   /bin/bash -c "$(curl -fsSL https://raw.githubusercontent.com/Homebrew/install/HEAD/install.sh)"
#   brew install ffmpeg sdl2 pkgconf
#
# Build:
#   make
#
# Run:
#   ./tbreceiver              # fullscreen
#   ./tbreceiver --windowed   # debug windowed
#
# Linux target (later): identical sources, swap LDFLAGS to pkgconf on
#   libavcodec libavutil sdl2 ; drop -framework lines.

CC       ?= clang
PKG      ?= pkgconf
APP_VERSION ?= 3.6.1-rc.2
APP_BUILD   ?= dev

MACOSX_DEPLOYMENT_TARGET ?= 10.15
export MACOSX_DEPLOYMENT_TARGET

CFLAGS   += -O2 -g -Wall -Wextra -Wno-unused-parameter -std=c11
CFLAGS   += $(shell $(PKG) --cflags libavcodec libavutil libswscale sdl2)
CFLAGS   += -DTB_RECEIVER_VERSION=\"$(APP_VERSION)\" -DTB_RECEIVER_BUILD=\"$(APP_BUILD)\"
CFLAGS   += -DTB_LANGUAGE_SOURCE_DIR='"$(shell cd ../Languages && pwd)"'
# iDisplay branding; the wire protocol and Bonjour service type are unchanged.
TB_PRODUCT_NAME ?= iDisplay Receiver
TB_BONJOUR_PREFIX ?= iDisplay
CFLAGS   += -DTB_PRODUCT_NAME='"$(TB_PRODUCT_NAME)"' -DTB_BONJOUR_PREFIX='"$(TB_BONJOUR_PREFIX)"'

LDFLAGS  += $(shell $(PKG) --libs libavcodec libavutil libswscale sdl2)

UNAME_S  := $(shell uname -s)
ifeq ($(UNAME_S),Darwin)
LDFLAGS  += -framework ApplicationServices -framework AppKit -framework AVFoundation -framework CoreImage -framework ImageIO -framework CoreFoundation -framework CoreGraphics -framework QuartzCore -framework VideoToolbox -framework CoreMedia -framework CoreVideo -framework IOSurface -framework CoreServices -framework CoreAudio -framework SystemConfiguration
endif

C_SRC = src/main.c src/sender_messages.c src/link_reader.c src/return_link.c src/video_pipeline.c src/net.c src/decoder.c src/display.c src/input_queue.c src/idle_watchdog.c src/receiver_profile.c src/tb_i18n.c
OBJC_SRC = src/tb_gesture_bridge.m src/tb_display_tweaks.m src/tb_status_menu.m src/tb_receiver_window.m src/tb_camera.m
OBJ = $(C_SRC:.c=.o) $(OBJC_SRC:.m=.o)
BIN = tbreceiver
DEPS = $(OBJ:.o=.d)
CONFIG = .build-config

all: $(BIN)

# Make does not otherwise notice changed flags, versions or deployment targets.
$(CONFIG): FORCE
	@printf '%s\n' '$(CC)' $(CFLAGS) $(LDFLAGS) "$(MACOSX_DEPLOYMENT_TARGET)" > $@.tmp
	@cmp -s $@.tmp $@ || cp $@.tmp $@
	@rm -f $@.tmp

-include $(DEPS)

$(BIN): $(OBJ) $(CONFIG)
	$(CC) -o $@ $(OBJ) $(LDFLAGS)

%.o: %.c $(CONFIG)
	$(CC) $(CFLAGS) -MMD -MP -c -o $@ $<

%.o: %.m $(CONFIG)
	$(CC) $(CFLAGS) -MMD -MP -fobjc-arc -c -o $@ $<

clean:
	rm -f $(OBJ) $(DEPS) $(CONFIG) $(BIN) $(TEST_BIN) $(TEST_INPUT_QUEUE_BIN) $(TEST_IDLE_WATCHDOG_BIN) $(TEST_RECEIVER_PROFILE_BIN) test_monitor_shield test_parser_yield test_stop_reason test_realtime test_return_link test_sender_messages test_speaker test_video_backpressure

# Unit tests for the packet parser. net.c is pure POSIX, so this needs no
# ffmpeg/SDL/pkgconf — it runs anywhere, including CI, with no hardware.
TEST_CFLAGS = -O2 -g -Wall -Wextra -Wno-unused-parameter -std=c11
TEST_LDFLAGS =
ifeq ($(UNAME_S),Darwin)
TEST_LDFLAGS += -framework CoreFoundation -framework SystemConfiguration
endif
TEST_BIN = test_net_parser
TEST_INPUT_QUEUE_BIN = test_input_queue
TEST_IDLE_WATCHDOG_BIN = test_idle_watchdog
TEST_RECEIVER_PROFILE_BIN = test_receiver_profile

test_net_parser: tests/test_net_parser.c src/net.c src/net.h src/proto.h
	$(CC) $(TEST_CFLAGS) -Isrc tests/test_net_parser.c src/net.c $(TEST_LDFLAGS) -o $@

$(TEST_INPUT_QUEUE_BIN): tests/test_input_queue.c src/input_queue.c src/input_queue.h
	$(CC) $(TEST_CFLAGS) -Isrc tests/test_input_queue.c src/input_queue.c -o $@

$(TEST_IDLE_WATCHDOG_BIN): tests/test_idle_watchdog.c src/idle_watchdog.c src/idle_watchdog.h
	$(CC) $(TEST_CFLAGS) -Isrc tests/test_idle_watchdog.c src/idle_watchdog.c -o $@

$(TEST_RECEIVER_PROFILE_BIN): tests/test_receiver_profile.c src/receiver_profile.c src/receiver_profile.h
	$(CC) $(TEST_CFLAGS) -Isrc tests/test_receiver_profile.c src/receiver_profile.c -o $@

test_parser_yield: tests/test_parser_yield.c src/net.c src/net.h src/proto.h
	$(CC) $(TEST_CFLAGS) -Isrc tests/test_parser_yield.c src/net.c $(TEST_LDFLAGS) -o $@

test_stop_reason: tests/test_stop_reason.c src/stop_reason.h
	$(CC) $(TEST_CFLAGS) -Isrc tests/test_stop_reason.c -o $@

src/main.o: src/stop_reason.h

test_sender_messages: tests/test_sender_messages.c src/sender_messages.c src/sender_messages.h src/proto.h
	$(CC) $(TEST_CFLAGS) -Isrc tests/test_sender_messages.c src/sender_messages.c -o $@

test_speaker: tests/test_speaker.c src/speaker.h ../../shared-c/playout.h
	$(CC) $(TEST_CFLAGS) -Isrc tests/test_speaker.c -o $@

test_return_link: tests/test_return_link.c src/return_link.c src/return_link.h src/return_outbox.h src/proto.h
	$(CC) $(TEST_CFLAGS) -pthread -Isrc tests/test_return_link.c src/return_link.c -o $@

test_realtime: tests/test_realtime.c src/keyboard_capture.h ../../shared-c/playout.h ../../helper-macos/Sources/IDisplayWire/include/LatencyProbe.h
	$(CC) $(TEST_CFLAGS) -Isrc tests/test_realtime.c -o $@

ifeq ($(UNAME_S),Darwin)
test_video_backpressure: tests/test_video_backpressure.c src/video_pipeline.c src/video_pipeline.h src/decoder.h src/proto.h
	$(CC) $(TEST_CFLAGS) -Isrc tests/test_video_backpressure.c src/video_pipeline.c -framework CoreVideo -framework CoreFoundation -o $@

test: test-video-backpressure
.PHONY: test-video-backpressure
test-video-backpressure: test_video_backpressure
	./test_video_backpressure
endif

test: $(TEST_BIN) $(TEST_INPUT_QUEUE_BIN) $(TEST_IDLE_WATCHDOG_BIN) $(TEST_RECEIVER_PROFILE_BIN) test_parser_yield test_stop_reason test_realtime test_return_link test_sender_messages test_speaker
	./$(TEST_BIN)
	./$(TEST_INPUT_QUEUE_BIN)
	./$(TEST_IDLE_WATCHDOG_BIN)
	./$(TEST_RECEIVER_PROFILE_BIN)
	./test_parser_yield
	./test_stop_reason
	./test_realtime
	./test_return_link
	./test_sender_messages
	./test_speaker

# AppKit lifecycle coverage requires a logged-in macOS GUI session.
test_monitor_shield: tests/test_monitor_shield.m src/tb_gesture_bridge.m src/tb_gesture_bridge.h
	$(CC) -fobjc-arc -framework AppKit -framework AVFoundation -framework CoreImage -framework ImageIO -framework CoreGraphics tests/test_monitor_shield.m -o $@

test-monitor-shield: test_monitor_shield
	./test_monitor_shield

.PHONY: all clean test test-monitor-shield FORCE
FORCE:
