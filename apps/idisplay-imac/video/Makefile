CC ?= cc
PKG_CONFIG ?= pkg-config

CPPFLAGS += $(shell $(PKG_CONFIG) --cflags libdrm)
CFLAGS ?= -O2 -g
CFLAGS += -std=c11 -Wall -Wextra -Werror -Wpedantic
LDLIBS += $(shell $(PKG_CONFIG) --libs libdrm)

STREAM_CPPFLAGS := $(shell $(PKG_CONFIG) --cflags gbm egl glesv2 alsa samplerate cairo)
STREAM_LDLIBS := $(shell $(PKG_CONFIG) --libs gbm egl glesv2 alsa samplerate cairo)

.PHONY: all clean test stream stream-test

all: stream

test: stream-test

stream: imac5k-stream

imac5k-stream: ../../shared-c/playout.h ../../helper-macos/Sources/IDisplayWire/include/IDisplayWire.h ../../helper-macos/Sources/IDisplayWire/include/LatencyProbe.h imac5k-stream.c imac5k-audio.c imac5k-audio.h imac5k-kms.c imac5k-kms.h imac5k-overlay.c imac5k-overlay.h
	$(CC) $(CPPFLAGS) $(STREAM_CPPFLAGS) $(CFLAGS) -pthread imac5k-stream.c imac5k-audio.c imac5k-kms.c imac5k-overlay.c -o $@ $(LDFLAGS) $(LDLIBS) $(STREAM_LDLIBS)

stream-test: imac5k-stream
	./imac5k-stream --self-test

clean:
	rm -f imac5k-stream
