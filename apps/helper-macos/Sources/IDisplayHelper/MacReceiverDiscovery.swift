import Darwin
import Foundation
import IDisplayShared
import IDisplayWire
import Network

// Discovery of Macs running the iDisplay Receiver (apps/receiver-macos).
// The receiver is the vendored TargetBridge receiver, so it keeps the
// TargetBridge Bonjour service type and advertises its addresses per link in
// the TXT record: tbIP, usbIP, ethernetIP, wifiIP, netIP and ip.

let macReceiverServiceType = "_idisplay-rx._tcp"

let macReceiverPort = UInt16(TB_PORT)

struct MacReceiverEndpoint: Equatable, Sendable {
    let host: String
    let link: IDisplayLinkKind
}

struct MacReceiverCandidate: Equatable, Sendable {
    let name: String
    let receiverID: String?
    let endpoints: [MacReceiverEndpoint]
    let supportsHEVCDecode: Bool
    let supportsHEVCSoftwareDecode: Bool

    /// Builds a candidate from a TXT record. Endpoints are ordered from the
    /// fastest link to the slowest and deduplicated by address.
    init?(serviceName: String, txt: [String: String]) {
        var endpoints: [MacReceiverEndpoint] = []
        func add(_ key: String, _ link: IDisplayLinkKind) {
            guard let raw = txt[key]?.trimmingCharacters(in: .whitespaces),
                  Self.isIPv4Literal(raw),
                  !endpoints.contains(where: { $0.host == raw }) else {
                return
            }
            endpoints.append(MacReceiverEndpoint(host: raw, link: link))
        }
        add("tbIP", .thunderbolt)
        add("usbIP", .usb)
        add("ethernetIP", .ethernet)
        add("wifiIP", .wifi)
        add("netIP", .network)
        add("ip", .network)
        guard !endpoints.isEmpty else {
            return nil
        }

        let advertisedName = txt["name"]?.trimmingCharacters(in: .whitespaces)
        name = (advertisedName?.isEmpty == false ? advertisedName : nil) ?? serviceName
        receiverID = txt["receiverID"]
        self.endpoints = endpoints
        supportsHEVCDecode = txt["supportsHEVCDecode"] == "1"
        supportsHEVCSoftwareDecode = txt["supportsHEVCSoftwareDecode"] == "1"
    }

    /// Generic addresses can still be tried on a socket bound to a wired
    /// interface. Explicit Wi-Fi endpoints require opt-in.
    func preferredEndpoints(allowWiFi: Bool) -> [MacReceiverEndpoint] {
        endpoints.filter { endpoint in
            switch endpoint.link {
            case .thunderbolt, .usb, .ethernet, .network:
                return true
            case .wifi, .unknown:
                return allowWiFi
            }
        }
    }

    static func isIPv4Literal(_ value: String) -> Bool {
        var address = in_addr()
        return value.withCString { inet_pton(AF_INET, $0, &address) } == 1
    }

    static func linkRank(_ link: IDisplayLinkKind) -> Int {
        switch link {
        case .thunderbolt: return 0
        case .usb: return 1
        case .ethernet: return 2
        case .wifi: return 3
        case .network: return 4
        case .unknown: return 5
        }
    }
}

final class MacReceiverDiscovery: @unchecked Sendable {
    private let browser: NWBrowser
    private let queue = DispatchQueue(label: "com.mattiaippoliti.idisplay.helper.mac-receiver-discovery")
    private let lock = NSLock()
    private var candidates: [MacReceiverCandidate] = []
    private let onChange: @Sendable () -> Void

    init(onChange: @escaping @Sendable () -> Void) {
        self.onChange = onChange
        let parameters = NWParameters.tcp
        parameters.includePeerToPeer = false
        browser = NWBrowser(
            for: .bonjourWithTXTRecord(type: macReceiverServiceType, domain: nil),
            using: parameters
        )
        browser.browseResultsChangedHandler = { [weak self] results, _ in
            self?.update(results)
        }
        browser.stateUpdateHandler = { state in
            if case .failed(let error) = state {
                fputs("iDisplay Helper: Mac receiver browse failed: \(error)\n", stderr)
            }
        }
        browser.start(queue: queue)
    }

    deinit {
        browser.cancel()
    }

    /// The receiver with the fastest allowed link, if any.
    func bestReceiver(allowWiFi: Bool) -> MacReceiverCandidate? {
        lock.lock()
        defer { lock.unlock() }
        return Self.best(in: candidates, allowWiFi: allowWiFi)
    }

    static func best(
        in candidates: [MacReceiverCandidate],
        allowWiFi: Bool
    ) -> MacReceiverCandidate? {
        candidates
            .filter { !$0.preferredEndpoints(allowWiFi: allowWiFi).isEmpty }
            .min { lhs, rhs in
                let left = MacReceiverCandidate.linkRank(
                    lhs.preferredEndpoints(allowWiFi: allowWiFi)[0].link
                )
                let right = MacReceiverCandidate.linkRank(
                    rhs.preferredEndpoints(allowWiFi: allowWiFi)[0].link
                )
                return left == right ? lhs.name < rhs.name : left < right
            }
    }

    private func update(_ results: Set<NWBrowser.Result>) {
        var found: [MacReceiverCandidate] = []
        for result in results {
            guard case .service(let name, _, _, _) = result.endpoint,
                  case .bonjour(let record) = result.metadata else {
                continue
            }
            let txt = record.dictionary
            if let candidate = MacReceiverCandidate(serviceName: name, txt: txt),
               !found.contains(where: { $0.receiverID != nil && $0.receiverID == candidate.receiverID }) {
                found.append(candidate)
            }
        }

        lock.lock()
        let changed = found != candidates
        candidates = found
        lock.unlock()
        if changed {
            onChange()
        }
    }

    static func selfTest() -> Bool {
        guard let candidate = MacReceiverCandidate(
            serviceName: "iDisplay iMac",
            txt: [
                "name": "iMac",
                "receiverID": "abc",
                "ip": "192.168.1.20",
                "tbIP": "169.254.10.2",
                "ethernetIP": "192.168.1.20",
                "wifiIP": "192.168.1.21",
                "supportsHEVCDecode": "1",
            ]
        ) else {
            return false
        }
        let cabled = candidate.preferredEndpoints(allowWiFi: false)
        let all = candidate.preferredEndpoints(allowWiFi: true)
        guard candidate.name == "iMac",
              candidate.supportsHEVCDecode,
              !candidate.supportsHEVCSoftwareDecode,
              cabled.map(\.link) == [.thunderbolt, .ethernet],
              all.map(\.link) == [.thunderbolt, .ethernet, .wifi],
              MacReceiverCandidate(serviceName: "x", txt: ["ip": "not-an-ip"]) == nil
        else {
            return false
        }

        guard let wifiOnly = MacReceiverCandidate(
            serviceName: "MacBook",
            txt: ["wifiIP": "10.0.0.5"]
        ) else {
            return false
        }
        guard best(in: [wifiOnly, candidate], allowWiFi: false) == candidate,
              best(in: [wifiOnly], allowWiFi: false) == nil,
              best(in: [wifiOnly], allowWiFi: true) == wifiOnly,
              let legacy = MacReceiverCandidate(serviceName: "Legacy receiver", txt: ["ip": "10.0.0.7"]),
              legacy.preferredEndpoints(allowWiFi: false).map(\.link) == [.network]
        else {
            return false
        }
        return true
    }
}
