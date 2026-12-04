import Darwin
import Testing
@testable import IDisplayHelper

/// The appliance route of the speaker relay, against a socket pair standing in
/// for the iMac's audio port.
struct ApplianceAudioDestinationTests {
    private final class Link {
        private(set) var opens = 0
        private(set) var peers: [Int32] = []
        var refuse = false

        /// What the destination calls to connect: one end of a new pair.
        func open() throws -> Int32 {
            opens += 1
            if refuse { throw LinkRefused() }
            var pair: [Int32] = [-1, -1]
            precondition(socketpair(AF_UNIX, SOCK_STREAM, 0, &pair) == 0)
            var on: Int32 = 1
            setsockopt(pair[0], SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
            peers.append(pair[1])
            return pair[0]
        }

        func read(_ count: Int, from peer: Int32) -> [UInt8] {
            var bytes = [UInt8](repeating: 0, count: count)
            let received = bytes.withUnsafeMutableBytes { recv(peer, $0.baseAddress, count, MSG_WAITALL) }
            return received == count ? bytes : []
        }

        /// True when the destination closed its end and left nothing unread.
        func isClosedAndEmpty(_ peer: Int32) -> Bool {
            var byte: UInt8 = 0
            return recv(peer, &byte, 1, 0) == 0
        }

        /// The iMac goes away.
        func hangUp(_ index: Int) {
            close(peers[index])
            peers[index] = -1
        }

        deinit { peers.filter { $0 >= 0 }.forEach { close($0) } }
    }

    private struct LinkRefused: Error {}

    private func destination(_ link: Link) throws -> ApplianceAudioDestination {
        ApplianceAudioDestination(
            control: try IDisplayControlSender(videoTarget: "[fe80::1%lo0]:59202"),
            open: link.open
        )
    }

    private func header(sequence: UInt8, frames: UInt8, pts: UInt8) -> [UInt8] {
        [
            0x49, 0x44, 0x53, 0x41, 0x55, 0x44, 0x30, 0x32,
            0x00, 0x00, 0x00, 0x28,
            0, 0, 0, 0, 0, 0, 0, sequence,
            0, 0, 0, 0, 0, 0, 0, pts,
            0, 0, 0, frames,
            0x00, 0x00, 0xbb, 0x80, 0x00, 0x02, 0x00, 0x01,
        ]
    }

    @Test func blocksGoOutAsHeaderThenPCMOnOneConnection() throws {
        let link = Link()
        let audio = try destination(link)
        #expect(link.opens == 0)

        audio.sendAudio(pcm: [1, 2, 3, 4], frameCount: 1, ptsNanos: 9)
        audio.sendAudio(pcm: [5, 6, 7, 8, 9, 10, 11, 12], frameCount: 2, ptsNanos: 10)

        #expect(link.opens == 1)
        #expect(link.read(44, from: link.peers[0]) == header(sequence: 0, frames: 1, pts: 9) + [1, 2, 3, 4])
        #expect(link.read(48, from: link.peers[0])
            == header(sequence: 1, frames: 2, pts: 10) + [5, 6, 7, 8, 9, 10, 11, 12])
    }

    /// The worker counts sequence numbers to find lost audio. A block the
    /// iMac never got must not leave a hole.
    @Test func aBlockThatFailsLeavesItsSequenceNumberToTheNextBlock() throws {
        let link = Link()
        let audio = try destination(link)
        audio.sendAudio(pcm: [1, 2, 3, 4], frameCount: 1, ptsNanos: 1)
        #expect(link.read(44, from: link.peers[0]).count == 44)

        link.hangUp(0)
        audio.sendAudio(pcm: [5, 6, 7, 8], frameCount: 1, ptsNanos: 2)
        #expect(link.opens == 1)

        audio.sendAudio(pcm: [9, 10, 11, 12], frameCount: 1, ptsNanos: 3)
        #expect(link.opens == 2)
        #expect(link.read(44, from: link.peers[1]) == header(sequence: 1, frames: 1, pts: 3) + [9, 10, 11, 12])
    }

    @Test func aRefusedConnectionDropsTheBlockAndTheNextOneTriesAgain() throws {
        let link = Link()
        let audio = try destination(link)
        link.refuse = true
        audio.sendAudio(pcm: [1, 2, 3, 4], frameCount: 1, ptsNanos: 1)
        link.refuse = false
        audio.sendAudio(pcm: [5, 6, 7, 8], frameCount: 1, ptsNanos: 2)

        #expect(link.opens == 2)
        #expect(link.read(44, from: link.peers[0]) == header(sequence: 0, frames: 1, pts: 2) + [5, 6, 7, 8])
    }

    @Test func afterTheRelayStopsItClosesAndConnectsNoMore() throws {
        let link = Link()
        let audio = try destination(link)
        audio.sendAudio(pcm: [1, 2, 3, 4], frameCount: 1, ptsNanos: 1)
        #expect(link.read(44, from: link.peers[0]).count == 44)

        audio.audioRelayStopped()
        #expect(link.isClosedAndEmpty(link.peers[0]))
        audio.sendAudio(pcm: [5, 6, 7, 8], frameCount: 1, ptsNanos: 2)
        #expect(link.opens == 1)
    }
}
