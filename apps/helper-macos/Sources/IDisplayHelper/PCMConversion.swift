import Foundation

/// Sample conversions between the iDisplay Audio driver (32-bit float) and
/// the receivers (signed 16-bit little-endian). The two directions use
/// different scale factors on purpose: 32767 on the way out keeps +1 and -1
/// symmetric and inside Int16, 32768 on the way in keeps every Int16 inside
/// -1 ..< 1.
enum IDisplayPCM {
    /// One speaker sample from the driver. A NaN or infinite sample becomes
    /// silence, and anything beyond full scale is clamped before `gain`.
    static func int16(fromFloat sample: Float, gain: Float) -> Int16 {
        let finite = sample.isFinite ? sample : 0
        let clamped = min(1, max(-1, finite))
        return Int16((clamped * gain * 32_767).rounded())
    }

    /// Microphone samples from the receiver, interleaved stereo. Returns nil
    /// for an empty block or one that does not hold whole stereo frames.
    static func floats(fromS16LE pcm: Data) -> [Float32]? {
        let samples = pcm.count / 2
        guard samples > 0, pcm.count % 4 == 0 else { return nil }
        var floats = [Float32](repeating: 0, count: samples)
        pcm.withUnsafeBytes { raw in
            for index in 0..<samples {
                let value = Int16(littleEndian: raw.loadUnaligned(fromByteOffset: index * 2, as: Int16.self))
                floats[index] = Float32(value) / 32768
            }
        }
        return floats
    }
}
