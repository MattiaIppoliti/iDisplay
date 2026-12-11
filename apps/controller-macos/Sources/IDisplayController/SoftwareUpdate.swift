import Foundation

/// A release number as scripts/version writes it: three integers. Tags carry
/// a leading "v".
struct ReleaseVersion: Comparable, CustomStringConvertible, Hashable {
    let major: Int
    let minor: Int
    let patch: Int

    init(major: Int, minor: Int, patch: Int) {
        self.major = major
        self.minor = minor
        self.patch = patch
    }

    init?(_ text: String) {
        var text = Substring(text.trimmingCharacters(in: .whitespaces))
        if text.first == "v" || text.first == "V" { text = text.dropFirst() }
        let parts = text.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 3,
              parts.allSatisfy({ !$0.isEmpty && $0.allSatisfy(\.isASCII) && $0.allSatisfy(\.isNumber) }),
              let major = Int(parts[0]), let minor = Int(parts[1]), let patch = Int(parts[2]) else {
            return nil
        }
        self.init(major: major, minor: minor, patch: patch)
    }

    var description: String { "\(major).\(minor).\(patch)" }

    static func < (lhs: ReleaseVersion, rhs: ReleaseVersion) -> Bool {
        (lhs.major, lhs.minor, lhs.patch) < (rhs.major, rhs.minor, rhs.patch)
    }
}

/// The fields iDisplay reads from GitHub's "latest release" answer.
struct GitHubRelease: Decodable, Equatable {
    struct Asset: Decodable, Equatable {
        let name: String
        let browserDownloadURL: URL
        let size: Int
        /// "sha256:<hex>". GitHub has filled it in for every upload since
        /// mid-2025; older assets come without it.
        let digest: String?

        enum CodingKeys: String, CodingKey {
            case name
            case browserDownloadURL = "browser_download_url"
            case size
            case digest
        }
    }

    let tagName: String
    let htmlURL: URL
    let body: String?
    let draft: Bool
    let prerelease: Bool
    let assets: [Asset]

    enum CodingKeys: String, CodingKey {
        case tagName = "tag_name"
        case htmlURL = "html_url"
        case body
        case draft
        case prerelease
        case assets
    }
}

/// A newer release with an installer for this kind of Mac.
struct AvailableUpdate: Equatable {
    let version: ReleaseVersion
    let packageName: String
    let packageURL: URL
    let packageSize: Int
    /// Lowercase hex, or nil when the release did not publish one.
    let sha256: String?
    let notes: String
    let releasePage: URL
}

enum UpdateCheckResult: Equatable {
    case upToDate
    case available(AvailableUpdate)
    /// A newer tag whose installer for this Mac is not uploaded (yet).
    case newerWithoutPackage(ReleaseVersion, releasePage: URL)
}

enum SoftwareUpdate {
    /// update.json, attached to every release from v0.4.10 by
    /// scripts/update-manifest, in the shape of GitHub's release answer.
    /// It is an ordinary download from github.com, outside the API's limit
    /// of 60 requests an hour, which every Mac on one network shares.
    static let manifestURL = URL(string: "https://github.com/MattiaIppoliti/iDisplay/releases/latest/download/update.json")!
    /// The API answer, read only when the latest release has no update.json.
    static let latestReleaseURL = URL(string: "https://api.github.com/repos/MattiaIppoliti/iDisplay/releases/latest")!

    /// The installer the release ships for the architecture this binary was
    /// built for: apps/device-installer-macos/Makefile names them.
    static var packageName: String {
        #if arch(arm64)
        return "iDisplay.pkg"
        #else
        return "iDisplay-Intel.pkg"
        #endif
    }

    /// How long after one automatic check the next one is due.
    static let checkInterval: TimeInterval = 24 * 60 * 60

    static func result(
        of release: GitHubRelease,
        installed: ReleaseVersion,
        packageName: String = SoftwareUpdate.packageName
    ) -> UpdateCheckResult {
        guard !release.draft, !release.prerelease,
              let version = ReleaseVersion(release.tagName),
              version > installed else {
            return .upToDate
        }
        guard let asset = release.assets.first(where: { $0.name == packageName }),
              asset.browserDownloadURL.scheme == "https" else {
            return .newerWithoutPackage(version, releasePage: release.htmlURL)
        }
        return .available(AvailableUpdate(
            version: version,
            packageName: asset.name,
            packageURL: asset.browserDownloadURL,
            packageSize: asset.size,
            sha256: sha256Hex(fromDigest: asset.digest),
            notes: release.body?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "",
            releasePage: release.htmlURL
        ))
    }

    /// An automatic check runs at every launch, so a release published since
    /// the last check shows up when iDisplay opens; while it keeps running,
    /// one check a day.
    static func shouldCheck(atLaunch: Bool, lastCheck: Date?, now: Date) -> Bool {
        atLaunch || isDue(lastCheck: lastCheck, now: now)
    }

    static func isDue(lastCheck: Date?, now: Date) -> Bool {
        guard let lastCheck else { return true }
        // A clock set backwards would otherwise postpone the check for as
        // long as it was moved.
        return now < lastCheck || now.timeIntervalSince(lastCheck) >= checkInterval
    }

    /// The hex part of GitHub's "sha256:<64 hex digits>"; nil for any other
    /// algorithm or shape.
    static func sha256Hex(fromDigest digest: String?) -> String? {
        guard let digest, digest.hasPrefix("sha256:") else { return nil }
        let hex = digest.dropFirst("sha256:".count).lowercased()
        guard hex.count == 64, hex.allSatisfy(\.isHexDigit) else { return nil }
        return hex
    }

    /// True when pkgutil's --check-signature report names the team that
    /// signed the running app. Only a Developer ID build has a team; an
    /// ad-hoc build has nothing to compare against.
    static func packageSignature(_ report: String, matchesTeam team: String) -> Bool {
        report.split(separator: "\n").contains { line in
            let line = line.trimmingCharacters(in: .whitespaces)
            return line.contains("Developer ID Installer:") && line.hasSuffix("(\(team))")
        }
    }
}
