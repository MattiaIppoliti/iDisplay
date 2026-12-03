#ifndef IDISPLAY_WIRE_H
#define IDISPLAY_WIRE_H

#define IDS_AUDIO_PORT 59204
#define IDS_CONTROL_PORT 59203
#define IDS_VIDEO_PORT 59202
#define IDS_FRAME_MAGIC "IDS5K002"
#define IDS_CURSOR_MAGIC "IDSCUR01"
#define IDS_STOP_MAGIC "IDSEND01"
#define IDS_CAP_MAGIC "IDSCAP01"
#define IDS_AUDIO_MAGIC "IDSAUD02"
#define IDS_LOCAL_AUDIO_MAGIC "IDSLOC02"
#define IDS_VOLUME_MAGIC "IDSVOL02"
#define IDS_MUTE_MAGIC "IDSMUT02"
#define IDS_FRAME_HEADER_SIZE 64u
#define IDS_RECT_SIZE 16u
#define IDS_AUDIO_HEADER_SIZE 40u
#define IDS_VIDEO_SLICE_SIZE 32768
#define IDS_KEY_UP 0
#define IDS_KEY_DOWN 1
#define IDS_KEY_REPEAT 2
#define IDS_KEY_RELEASE_ALL 3
#define IDS_MEDIA_DOWN 4
#define IDS_MEDIA_UP 5
#define TB_PORT             59321
#define TB_PKT_HELLO_RECEIVER   0x10
#define TB_PKT_DISPLAY_PROFILE  0x11
#define TB_PKT_CREATE_SESSION_ACK 0x12
#define TB_PKT_UI_LANGUAGE      0x13
#define TB_PKT_PARAM_SETS       0x20
#define TB_PKT_FRAME            0x21
#define TB_PKT_RAW_FRAME        0x22  /* uncompressed NV12 planes (raw passthrough) */
#define TB_PKT_AUDIO_FRAME      0x23
#define TB_PKT_HEARTBEAT        0x30
#define TB_PKT_TEARDOWN         0x31
#define TB_PKT_CURSOR           0x32
#define TB_PKT_INPUT_EVENT      0x33
#define TB_PKT_INPUT_CONTROL    0x34
#define TB_PKT_BRIGHTNESS       0x35
#define TB_PKT_CLIPBOARD        0x36
#define TB_PKT_VOLUME           0x37
/* Display tweaks on the receiver's panel: JSON {"nightShift":bool,"trueTone":bool}.
 * Both are private CoreBrightness features, so the receiver reports whether it
 * can honour them in its display profile. */
#define TB_PKT_DISPLAY_TWEAKS   0x38
/* [action, key, modifiers]. Actions: up=0, down=1, repeat=2, release all=3
 * take a Mac virtual key code; media down=4, media up=5 take an NX_KEYTYPE
 * (volume, brightness, play) from the keyboard's media keys. */
#define TB_PKT_KEYBOARD_EVENT   0x39
/* Sender -> receiver JSON {"enabled":bool}: capture this Mac's microphone. */
#define TB_PKT_MIC_CONTROL      0x3A
/* Receiver -> sender: 48 kHz stereo signed 16-bit little-endian PCM. */
#define TB_PKT_MIC_FRAME        0x3B
/* A slice of a length-prefixed video packet. Negotiated in DISPLAY_PROFILE. */
#define TB_PKT_VIDEO_SLICE 0x3C
/* Sender -> receiver: the Mac's current cursor image, sent when it changes.
 * [u16 BE width px][u16 height px][u16 hot spot x px][u16 hot spot y px]
 * [u16 image pixels per CURSOR position unit x 100][width*height RGBA,
 * straight alpha]. CURSOR packets keep carrying the position; this only
 * replaces the drawing. */
#define TB_PKT_CURSOR_IMAGE     0x3D
/* Probe and acknowledgment payload: target packet type followed by BE32 stamp.
 * A negotiated sampled keyboard packet appends the same stamp to its three bytes. */
#define TB_PKT_PROBE            0x3E
#define TB_PKT_PROBE_ACK        0x3F
#include "LatencyProbe.h"
#define TB_PKT_TEST_DATA        0x40

#define TB_HDR_BYTES        5   /* 4 length + 1 type */

#endif
