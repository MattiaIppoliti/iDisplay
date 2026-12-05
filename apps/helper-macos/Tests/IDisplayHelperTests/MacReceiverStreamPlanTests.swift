import Foundation
import IDisplayShared
import Testing
@testable import IDisplayHelper

private func profile(
    width: Int = 5120,
    height: Int = 2880,
    hardwareHEVC: Bool? = nil,
    softwareHEVC: Bool? = nil
) -> MacReceiverDisplayProfile {
    MacReceiverDisplayProfile(
        panelWidth: width,
        panelHeight: height,
        supportsHEVCDecode: hardwareHEVC,
        supportsHEVCSoftwareDecode: softwareHEVC
    )
}

/// A Bonjour candidate that advertises the given HEVC decoders in its TXT
/// record, the way the receiver does ("1" means yes).
private func candidate(hardwareHEVC: Bool = false, softwareHEVC: Bool = false) -> MacReceiverCandidate {
    var txt = ["tbIP": "169.254.10.20"]
    if hardwareHEVC { txt["supportsHEVCDecode"] = "1" }
    if softwareHEVC { txt["supportsHEVCSoftwareDecode"] = "1" }
    return MacReceiverCandidate(serviceName: "iMac", txt: txt)!
}

/// One row of the quality ladder: width, height, bits per second, frames per second.
private struct Row: Equatable, CustomStringConvertible {
    let width: Int
    let height: Int
    let bitrate: Int
    let framesPerSecond: Int

    init(_ width: Int, _ height: Int, _ bitrate: Int, _ framesPerSecond: Int) {
        self.width = width
        self.height = height
        self.bitrate = bitrate
        self.framesPerSecond = framesPerSecond
    }

    var description: String { "\(width)x\(height) \(bitrate) b/s @\(framesPerSecond)" }
}

/// The encoding at every ladder level, top quality first.
private func ladder(
    _ profile: MacReceiverDisplayProfile,
    link: IDisplayLinkKind,
    preference: IDisplayCodecPreference
) -> [Row] {
    let plan = MacReceiverStreamPlan(
        profile: profile,
        advertised: candidate(),
        link: link,
        preference: preference,
        encoderSupportsHEVC: true
    )
    return MacReceiverQualityLadder.levels.map { level in
        let encoding = plan.encoding(at: level)
        return Row(encoding.width, encoding.height, encoding.bitrate, encoding.framesPerSecond)
    }
}

struct MacReceiverStreamPlanEncodingTests {
    /// HEVC at 0.07 bits per pixel per frame: 5120 * 2880 * 60 * 0.07 = 61 931 520.
    @Test func fiveKOverThunderboltWithHEVC() {
        #expect(ladder(profile(hardwareHEVC: true), link: .thunderbolt, preference: .automatic) == [
            Row(5120, 2880, 61_931_520, 60),
            Row(3840, 2160, 34_836_480, 60),
            Row(2560, 1440, 15_482_880, 60),
            // Half the frames, half the bits.
            Row(2560, 1440, 7_741_440, 30),
        ])
    }

    /// Wi-Fi caps the stream at 40 Mb/s, which only the full-size level hits.
    @Test func fiveKOverWiFiWithHEVC() {
        #expect(ladder(profile(hardwareHEVC: true), link: .wifi, preference: .automatic) == [
            Row(5120, 2880, 40_000_000, 60),
            Row(3840, 2160, 34_836_480, 60),
            Row(2560, 1440, 15_482_880, 60),
            Row(2560, 1440, 7_741_440, 30),
        ])
    }

    /// H.264 encoders stop at 4096 pixels wide, so the 5K panel is scaled to
    /// 4096x2304. H.264 gets 0.1 bits per pixel: 4096 * 2304 * 60 * 0.1.
    @Test func h264KeepsTheWidthWithin4096() {
        #expect(ladder(profile(), link: .thunderbolt, preference: .h264) == [
            Row(4096, 2304, 56_623_104, 60),
            Row(3840, 2160, 49_766_400, 60),
            Row(2560, 1440, 22_118_400, 60),
            Row(2560, 1440, 11_059_200, 30),
        ])
        #expect(ladder(profile(), link: .wifi, preference: .h264) == [
            Row(4096, 2304, 40_000_000, 60),
            Row(3840, 2160, 40_000_000, 60),
            Row(2560, 1440, 22_118_400, 60),
            Row(2560, 1440, 11_059_200, 30),
        ])
    }

    /// 4:2:0 chroma needs even dimensions, so odd sizes round down.
    @Test func oddSizesRoundDownToEven() {
        #expect(ladder(profile(width: 2879, height: 1799, hardwareHEVC: true), link: .thunderbolt, preference: .automatic) == [
            Row(2878, 1798, 21_733_504, 60),
            Row(2158, 1348, 12_217_732, 60),
            Row(1438, 898, 8_000_000, 60),
            Row(1438, 898, 4_000_000, 30),
        ])
    }

    /// A small panel never drops below 8 Mb/s at 60 fps.
    @Test func smallPanelsGetTheBitrateFloor() {
        #expect(ladder(profile(width: 1280, height: 720, hardwareHEVC: true), link: .ethernet, preference: .automatic) == [
            Row(1280, 720, 8_000_000, 60),
            Row(960, 540, 8_000_000, 60),
            Row(640, 360, 8_000_000, 60),
            Row(640, 360, 4_000_000, 30),
        ])
    }

    /// The receiver may ask for frames in a size other than its panel's.
    @Test func captureSizeFromTheProfileWins() {
        var scaled = profile(hardwareHEVC: true)
        scaled.captureWidth = 2560
        scaled.captureHeight = 1440
        #expect(ladder(scaled, link: .thunderbolt, preference: .automatic).first == Row(2560, 1440, 15_482_880, 60))
    }

    @Test func linksShareTheWiredOrTheWirelessCeiling() {
        let fiveK = profile(hardwareHEVC: true)
        for link in [IDisplayLinkKind.thunderbolt, .usb, .ethernet] {
            #expect(ladder(fiveK, link: link, preference: .automatic).first == Row(5120, 2880, 61_931_520, 60))
        }
        for link in [IDisplayLinkKind.wifi, .network, .unknown] {
            #expect(ladder(fiveK, link: link, preference: .automatic).first == Row(5120, 2880, 40_000_000, 60))
        }
    }
}

struct MacReceiverStreamPlanCodecTests {
    private func codec(
        _ preference: IDisplayCodecPreference,
        profile: MacReceiverDisplayProfile,
        advertised: MacReceiverCandidate = candidate(),
        encoderSupportsHEVC: Bool = true
    ) -> MacReceiverCodec {
        MacReceiverStreamPlan(
            profile: profile,
            advertised: advertised,
            link: .thunderbolt,
            preference: preference,
            encoderSupportsHEVC: encoderSupportsHEVC
        ).codec
    }

    @Test func automaticWantsAHardwareDecoder() {
        #expect(codec(.automatic, profile: profile(hardwareHEVC: true, softwareHEVC: false)) == .hevc)
        // Software HEVC decode cannot keep 60 fps on the Macs that need it.
        #expect(codec(.automatic, profile: profile(hardwareHEVC: false, softwareHEVC: true)) == .h264)
        #expect(codec(.automatic, profile: profile(hardwareHEVC: false, softwareHEVC: false)) == .h264)
    }

    @Test func anExplicitChoiceIsHonouredWhenTheReceiverCanDecodeIt() {
        #expect(codec(.hevc, profile: profile(hardwareHEVC: false, softwareHEVC: true)) == .hevc)
        #expect(codec(.hevc, profile: profile(hardwareHEVC: true, softwareHEVC: false)) == .hevc)
        #expect(codec(.hevc, profile: profile(hardwareHEVC: false, softwareHEVC: false)) == .h264)
        #expect(codec(.h264, profile: profile(hardwareHEVC: true, softwareHEVC: true)) == .h264)
    }

    @Test func withoutALocalHEVCEncoderEverythingIsH264() {
        let capable = profile(hardwareHEVC: true, softwareHEVC: true)
        #expect(codec(.hevc, profile: capable, encoderSupportsHEVC: false) == .h264)
        #expect(codec(.automatic, profile: capable, encoderSupportsHEVC: false) == .h264)
    }

    /// An older receiver leaves the HEVC fields out of its profile; what it
    /// advertised over Bonjour then decides.
    @Test func aProfileWithoutHEVCFieldsFallsBackToTheAdvertisedOnes() {
        let silent = profile()
        #expect(codec(.automatic, profile: silent, advertised: candidate(hardwareHEVC: true)) == .hevc)
        #expect(codec(.automatic, profile: silent, advertised: candidate()) == .h264)
        #expect(codec(.automatic, profile: silent, advertised: candidate(softwareHEVC: true)) == .h264)
        #expect(codec(.hevc, profile: silent, advertised: candidate(softwareHEVC: true)) == .hevc)
        #expect(codec(.hevc, profile: silent, advertised: candidate()) == .h264)
    }

    /// Each field falls back on its own, and a field the profile does carry
    /// beats the advertisement.
    @Test func theProfileBeatsTheAdvertisementFieldByField() {
        let both = candidate(hardwareHEVC: true, softwareHEVC: true)
        #expect(codec(.automatic, profile: profile(hardwareHEVC: false), advertised: both) == .h264)
        // Hardware denied by the profile, software taken from Bonjour.
        #expect(codec(.hevc, profile: profile(hardwareHEVC: false), advertised: both) == .hevc)
        #expect(codec(.hevc, profile: profile(hardwareHEVC: false, softwareHEVC: false), advertised: both) == .h264)
        #expect(codec(.automatic, profile: profile(hardwareHEVC: true), advertised: candidate()) == .hevc)
    }
}

struct MacReceiverStreamPlanFeatureTests {
    private func features(_ profile: MacReceiverDisplayProfile, link: IDisplayLinkKind) -> MacReceiverStreamPlan.Features {
        MacReceiverStreamPlan(
            profile: profile,
            advertised: candidate(),
            link: link,
            preference: .automatic,
            encoderSupportsHEVC: true
        ).features
    }

    private var current: MacReceiverDisplayProfile {
        MacReceiverDisplayProfile(
            panelWidth: 5120,
            panelHeight: 2880,
            supportsKeyboard: true,
            supportsAudio: true,
            supportsCursorImage: true,
            supportsSequencedAudio: true,
            supportsProbes: true,
            supportsVideoSlices: true,
            supportsMicrophone: true,
            supportsCamera: true
        )
    }

    @Test func aCurrentReceiverOverThunderboltGetsEverything() {
        #expect(features(current, link: .thunderbolt) == MacReceiverStreamPlan.Features(
            audio: true,
            microphone: true,
            camera: true,
            cursorImage: true,
            keyboard: true,
            sequencedAudio: true,
            probes: true,
            videoSlices: true
        ))
    }

    /// Keyboard, camera and microphone are for a physically connected
    /// receiver; every other link loses all three and keeps the rest.
    @Test func keyboardCameraAndMicrophoneNeedThunderbolt() {
        for link in [IDisplayLinkKind.usb, .ethernet, .wifi, .network, .unknown] {
            #expect(features(current, link: link) == MacReceiverStreamPlan.Features(
                audio: true,
                microphone: false,
                camera: false,
                cursorImage: true,
                keyboard: false,
                sequencedAudio: true,
                probes: true,
                videoSlices: true
            ), "\(link)")
        }
    }

    /// A receiver from before these fields existed: audio is on unless the
    /// profile says no, everything else is off unless it says yes.
    @Test func aProfileWithoutFeatureFieldsGetsAudioOnly() {
        let legacy = MacReceiverDisplayProfile(panelWidth: 2560, panelHeight: 1440)
        #expect(features(legacy, link: .thunderbolt) == MacReceiverStreamPlan.Features(
            audio: true,
            microphone: false,
            camera: false,
            cursorImage: false,
            keyboard: false,
            sequencedAudio: false,
            probes: false,
            videoSlices: false
        ))
    }

    @Test func eachFeatureFollowsItsOwnField() {
        var profile = current
        profile.supportsAudio = false
        #expect(features(profile, link: .thunderbolt).audio == false)
        #expect(features(profile, link: .thunderbolt).sequencedAudio == true)

        profile = current
        profile.supportsMicrophone = false
        #expect(features(profile, link: .thunderbolt).microphone == false)

        profile = current
        profile.supportsCamera = nil
        #expect(features(profile, link: .thunderbolt).camera == false)

        profile = current
        profile.supportsKeyboard = false
        #expect(features(profile, link: .thunderbolt).keyboard == false)

        profile = current
        profile.supportsCursorImage = nil
        profile.supportsProbes = false
        profile.supportsVideoSlices = nil
        profile.supportsSequencedAudio = false
        let reduced = features(profile, link: .thunderbolt)
        #expect(reduced.cursorImage == false)
        #expect(reduced.probes == false)
        #expect(reduced.videoSlices == false)
        #expect(reduced.sequencedAudio == false)
        #expect(reduced.audio == true)
    }
}
