"""Loopback smoke test with real decoding and SDL's software display and dummy audio."""
import json
import os
from pathlib import Path
import select
import shutil
import socket
import struct
import sys
import subprocess
import tempfile
import time

from mock_sender import WIRE, packet, split_annexb

BIN = Path(__file__).resolve().parents[1] / "tbreceiver"
SAMPLE = Path(__file__).with_name("testsrc2-128x96.h264")


def sample_stream():
    """One H.264 keyframe with its parameter sets, as Annex B.

    ffmpeg encodes it where it is installed. The receiver inside iDisplay.app
    needs no ffmpeg, so the job that tests it may have none: it reads the
    copy of the same picture kept next to this file.
    """
    if not shutil.which("ffmpeg"):
        return SAMPLE.read_bytes()
    return subprocess.check_output([
        "ffmpeg", "-v", "error", "-f", "lavfi", "-i", "testsrc2=size=128x96",
        "-frames:v", "1", "-threads", "1", "-c:v", "libx264", "-tune", "zerolatency",
        "-f", "h264", "pipe:1",
    ])


def wait_for_startup(sock):
    """The listening socket takes the connection before the receiver's main
    loop first runs. On a busy CI Mac the window and Bonjour setup in
    between has taken more than the 4 s every later packet gets."""
    if not select.select([sock], [], [], 30)[0]:
        raise TimeoutError("receiver accepted no client within 30 s of listening")


def connect():
    deadline = time.monotonic() + 5
    while time.monotonic() < deadline:
        try:
            sock = socket.create_connection(("127.0.0.1", WIRE["TB_PORT"]), timeout=2)
            sock.settimeout(4)
            return sock
        except ConnectionRefusedError:
            time.sleep(0.05)
    raise RuntimeError("receiver did not listen")


def send(sock, name, payload):
    if isinstance(payload, dict):
        payload = json.dumps(payload).encode()
    sock.sendall(packet(WIRE["TB_PKT_" + name], payload))


def read_exact(sock, size):
    result = bytearray()
    while len(result) < size:
        fragment = sock.recv(size - len(result))
        if not fragment:
            raise EOFError("receiver disconnected")
        result.extend(fragment)
    return bytes(result)


def receive(sock):
    length, kind = struct.unpack(">IB", read_exact(sock, 5))
    return kind, read_exact(sock, length - 1)


def exercise(sock, units, modern):
    kind, payload = receive(sock)
    assert kind == WIRE["TB_PKT_DISPLAY_PROFILE"]
    profile = json.loads(payload)
    assert all(profile[k] for k in ("supportsVideoSlices", "supportsProbes", "supportsSequencedAudio"))
    assert not profile["supportsKeyboard"]  # loopback must never grant keyboard access
    assert not profile["supportsCamera"]  # camera sharing requires a direct Thunderbolt link
    assert not profile["supportsMicrophone"]  # so does the microphone: nothing authenticates a LAN peer
    send(sock, "HELLO_RECEIVER", {"senderName": "Loopback", "supportsProbes": modern})
    sps, pps = [next(n for n in units if n[0] & 31 == k) for k in (7, 8)]
    send(sock, "PARAM_SETS", bytes([1, 2]) + b"".join(struct.pack(">I", len(n)) + n for n in (sps, pps)))
    frame = next(n for n in units if n[0] & 31 == 5)
    frame_payload = struct.pack(">I", len(frame)) + frame
    if modern:
        stamps = {WIRE["TB_PKT_" + name]: stamp for name, stamp in
                  (("FRAME", 201), ("CURSOR", 202), ("AUDIO_FRAME", 203))}
        def mark(name):
            kind = WIRE["TB_PKT_" + name]
            send(sock, "PROBE", struct.pack(">BI", kind, stamps[kind]))
        framed = packet(WIRE["TB_PKT_FRAME"], frame_payload)
        mark("FRAME")
        send(sock, "VIDEO_SLICE", framed[:9])
        mark("CURSOR")
        send(sock, "CURSOR", {"x": 1, "y": 2, "width": 10, "height": 20, "visible": True})
        send(sock, "SEQUENCED_AUDIO", struct.pack(">I", 10) + bytes(480 * 4))
        # A dropped block must let subsequent samples play and acknowledge the new marker.
        mark("AUDIO_FRAME")
        for seq in (12, 13, 14):
            send(sock, "SEQUENCED_AUDIO", struct.pack(">I", seq) + bytes(480 * 4))
        for i in range(9, len(framed), 8192):
            send(sock, "VIDEO_SLICE", framed[i:i+8192])
        # A client off the Thunderbolt link that asks for the microphone,
        # with video already on screen, must still get no microphone audio.
        send(sock, "MIC_CONTROL", {"enabled": True})
        deadline = time.monotonic() + 5
        quiet_until = time.monotonic() + 1.5
        while stamps or time.monotonic() < quiet_until:
            if time.monotonic() > deadline:
                raise RuntimeError(f"missing acknowledgments {stamps}")
            if not select.select([sock], [], [], 0.25)[0]:
                continue
            kind, payload = receive(sock)
            assert kind != WIRE["TB_PKT_MIC_FRAME"], "microphone audio sent to a loopback client"
            if kind == WIRE["TB_PKT_PROBE_ACK"]:
                target, stamp = struct.unpack(">BI", payload)
                assert stamps.pop(target) == stamp
    else:
        send(sock, "FRAME", frame_payload)
        send(sock, "AUDIO_FRAME", bytes(480 * 4))
    send(sock, "TEARDOWN", {"reason": "stopped"})
    # The receiver must release the fd and be ready for the next protocol version.
    while sock.recv(4096):
        pass


def main():
    units = split_annexb(sample_stream())
    with tempfile.TemporaryFile(mode="w+") as log:
        proc = subprocess.Popen([sys.argv[1] if len(sys.argv) > 1 else str(BIN), "--windowed"], stdout=log, stderr=log, env={
            **os.environ, "SDL_VIDEODRIVER": "dummy", "SDL_AUDIODRIVER": "dummy",
            "TB_RECEIVER_RENDER_DRIVER": "software",
        })
        try:
            for session, modern in enumerate((True, False, True)):
                with connect() as sock:
                    assert proc.poll() is None
                    if session == 0:
                        wait_for_startup(sock)
                    exercise(sock, units, modern)
        except Exception:
            log.seek(0)
            print(log.read())
            raise
        finally:
            proc.terminate()
            proc.wait(timeout=5)
    print("loopback: video, cursor and audio effect acknowledgments, no microphone off Thunderbolt, legacy reconnect passed")


if __name__ == "__main__":
    main()
