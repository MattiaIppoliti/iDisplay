CC ?= cc
PKG_CONFIG ?= pkg-config

CPPFLAGS += $(shell $(PKG_CONFIG) --cflags libdrm)
CFLAGS ?= -O2 -g
CFLAGS += -std=c11 -Wall -Wextra -Werror -Wpedantic
LDLIBS += $(shell $(PKG_CONFIG) --libs libdrm)

# Expanded when the worker is built, so host-test needs no pkg-config.
STREAM_CPPFLAGS = $(shell $(PKG_CONFIG) --cflags gbm egl glesv2 alsa samplerate cairo)
STREAM_LDLIBS = $(shell $(PKG_CONFIG) --libs gbm egl glesv2 alsa samplerate cairo)

WIRE := ../../helper-macos/Sources/IDisplayWire/include/IDisplayWire.h ../../helper-macos/Sources/IDisplayWire/include/LatencyProbe.h
HOST_CFLAGS := -O2 -std=c11 -Wall -Wextra -Werror -Wpedantic
RECEIVER := imac5k-receiver.c imac5k-receiver.h imac5k-receiver-test.c

.PHONY: all clean test stream stream-test host-test

all: stream

test: stream-test

stream: imac5k-stream

imac5k-stream: ../../shared-c/playout.h $(WIRE) imac5k-stream.c imac5k-core.h imac5k-core-test.c $(RECEIVER) imac5k-audio.c imac5k-audio.h imac5k-kms.c imac5k-kms.h imac5k-overlay.c imac5k-overlay.h
	$(CC) $(CPPFLAGS) $(STREAM_CPPFLAGS) $(CFLAGS) -pthread imac5k-stream.c imac5k-core-test.c imac5k-receiver.c imac5k-receiver-test.c imac5k-audio.c imac5k-kms.c imac5k-overlay.c -o $@ $(LDFLAGS) $(LDLIBS) $(STREAM_LDLIBS)

stream-test: imac5k-stream
	./imac5k-stream --self-test

# The worker's rules without its Linux libraries: any machine with a C compiler.
host-test: imac5k-core-test imac5k-receiver-test
	./imac5k-core-test
	./imac5k-receiver-test

imac5k-core-test: imac5k-core-test.c imac5k-core.h $(WIRE)
	$(CC) $(HOST_CFLAGS) -DIDISPLAY_CORE_TEST_MAIN imac5k-core-test.c -o $@

# The receiver thread and its mailbox need pthread and a socket pair.
imac5k-receiver-test: $(RECEIVER) imac5k-core.h $(WIRE)
	$(CC) $(HOST_CFLAGS) -pthread -DIDISPLAY_RECEIVER_TEST_MAIN imac5k-receiver-test.c imac5k-receiver.c -o $@

clean:
	rm -f imac5k-stream imac5k-core-test imac5k-receiver-test
