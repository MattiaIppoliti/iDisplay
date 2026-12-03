import Foundation
import IDisplayWire

/// Bounded by playback duration, independent of the capture callback size.
/// Only unsent positions and heartbeats are replaceable. The wire sequence
/// advances before eviction so the playout device can detect a discontinuity.
struct ReceiverRealtimePackets {
    var cursor: Data?
    var heartbeat: Data?
    var keyboardAck: Data?
    private var audio: [(frames: Int, packet: Data)] = []
    private var frames = 0
    private var sequence: UInt32 = 0

    mutating func addPCM(_ pcm: Data, sequenced: Bool, marker: Data?) {
        guard !pcm.isEmpty, pcm.count % 4 == 0 else { return }
        let count = pcm.count / 4
        var payload = Data()
        if sequenced { MacReceiverWire.appendUInt32BE(&payload, sequence) }
        sequence &+= 1
        payload.append(pcm)
        let packet = MacReceiverWire.packet(sequenced ? .sequencedAudio : .audioFrame, payload)
        while !audio.isEmpty && frames + count > 960 {
            frames -= audio.removeFirst().frames
        }
        audio.append((count, marker.map { $0 + packet } ?? packet))
        frames += count
    }

    mutating func take() -> [Data] {
        let packets = [cursor, keyboardAck, heartbeat].compactMap { $0 } + audio.map(\.packet)
        cursor = nil
        keyboardAck = nil
        heartbeat = nil
        audio.removeAll(keepingCapacity: true)
        frames = 0
        return packets
    }
}

enum ReceiverPacketWriter {
    static func video(_ packet: Data, slicing: Bool, write: (Data) -> Void, flushRealtime: () -> Void) {
        let limit = Int(IDS_VIDEO_SLICE_SIZE)
        flushRealtime()
        guard slicing, packet.count > limit else { write(packet); return }
        var offset = 0
        while offset < packet.count {
            let end = min(offset + limit, packet.count)
            write(MacReceiverWire.packet(.videoSlice, packet[offset..<end]))
            offset = end
            flushRealtime()
        }
    }

    static func selfTest() -> Bool {
        let limit = Int(IDS_VIDEO_SLICE_SIZE)
        let video = MacReceiverWire.packet(.frame, Data(repeating: 7, count: limit * 2))
        let pointer = MacReceiverWire.packet(.cursor, Data([1]))
        var pending = ReceiverRealtimePackets()
        var sent: [Data] = []
        self.video(video, slicing: true) { slice in
            sent.append(slice)
            if sent.count == 1 {
                pending.cursor = pointer
                for _ in 0..<3 { pending.addPCM(Data(count: 480 * 4), sequenced: true, marker: nil) }
            }
        } flushRealtime: { sent.append(contentsOf: pending.take()) }
        guard sent.count == 6, sent[1] == pointer,
              sent[2][4] == MacReceiverPacketType.sequencedAudio.rawValue,
              sent[2][8] == 1, sent[3][8] == 2,
              [sent[0], sent[4], sent[5]].map({ Data($0.dropFirst(5)) }).reduce(Data(), +) == video else { return false }
        sent.removeAll()
        self.video(video, slicing: false, write: { sent.append($0) }, flushRealtime: {})
        return sent == [video]
    }
}
