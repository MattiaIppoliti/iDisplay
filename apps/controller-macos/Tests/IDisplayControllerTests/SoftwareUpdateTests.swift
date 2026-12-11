import Foundation
import Testing
@testable import IDisplayController

struct SoftwareUpdateTests {
    @Test func versionsReadTagsAndBundleVersions() {
        #expect(ReleaseVersion("v0.4.5") == ReleaseVersion(major: 0, minor: 4, patch: 5))
        #expect(ReleaseVersion("0.4.5") == ReleaseVersion(major: 0, minor: 4, patch: 5))
        #expect(ReleaseVersion("0.4.5")?.description == "0.4.5")
        #expect(ReleaseVersion("0.4") == nil)
        #expect(ReleaseVersion("v1.2.3-beta") == nil)
        #expect(ReleaseVersion("1..3") == nil)
        #expect(ReleaseVersion("") == nil)
        // Arabic-Indic digits count as numbers to Character but not to Int.
        #expect(ReleaseVersion("١.٢.٣") == nil)
    }

    @Test func versionsCompareByNumberNotByText() {
        #expect(ReleaseVersion("0.10.0")! > ReleaseVersion("0.9.9")!)
        #expect(ReleaseVersion("1.0.0")! > ReleaseVersion("0.99.99")!)
        #expect(!(ReleaseVersion("0.4.4")! < ReleaseVersion("0.4.4")!))
    }

    @Test func theLatestReleaseDecodesFromGitHubsAnswer() throws {
        let release = try JSONDecoder().decode(GitHubRelease.self, from: Data(Self.latestJSON.utf8))
        #expect(release.tagName == "v0.4.6")
        #expect(release.assets.count == 3)
        #expect(release.assets[0].digest?.hasPrefix("sha256:") == true)
        #expect(release.assets[2].digest == nil)
    }

    @Test func aNewerReleaseOffersThisMacsInstaller() throws {
        let release = try Self.latest()
        let result = SoftwareUpdate.result(of: release, installed: ReleaseVersion("0.4.4")!, packageName: "iDisplay.pkg")
        guard case .available(let update) = result else {
            Issue.record("expected an update, got \(result)")
            return
        }
        #expect(update.version == ReleaseVersion("0.4.6"))
        #expect(update.packageName == "iDisplay.pkg")
        #expect(update.packageURL.absoluteString == "https://github.com/MattiaIppoliti/iDisplay/releases/download/v0.4.6/iDisplay.pkg")
        #expect(update.packageSize == 1_130_000)
        #expect(update.sha256 == "73a4a3c3f1faca91318c5bae5bb3b1c3c55573dfed169db566f3276c7d0ecd5e")
        #expect(update.notes == "Fixes.")
    }

    @Test func theIntelBuildPicksTheIntelInstallerNotAPrefixMatch() throws {
        let release = try Self.latest()
        let result = SoftwareUpdate.result(of: release, installed: ReleaseVersion("0.4.4")!, packageName: "iDisplay-Intel.pkg")
        guard case .available(let update) = result else {
            Issue.record("expected an update, got \(result)")
            return
        }
        #expect(update.packageName == "iDisplay-Intel.pkg")
        // That asset was uploaded before GitHub kept digests.
        #expect(update.sha256 == nil)
    }

    @Test func theSameOrAnOlderReleaseIsUpToDate() throws {
        let release = try Self.latest()
        #expect(SoftwareUpdate.result(of: release, installed: ReleaseVersion("0.4.6")!) == .upToDate)
        #expect(SoftwareUpdate.result(of: release, installed: ReleaseVersion("0.5.0")!) == .upToDate)
    }

    @Test func draftsAndPrereleasesAreNeverOffered() throws {
        for flag in ["draft", "prerelease"] {
            let json = Self.latestJSON.replacingOccurrences(of: "\"\(flag)\": false", with: "\"\(flag)\": true")
            let release = try JSONDecoder().decode(GitHubRelease.self, from: Data(json.utf8))
            #expect(SoftwareUpdate.result(of: release, installed: ReleaseVersion("0.4.4")!) == .upToDate)
        }
    }

    @Test func aNewerReleaseWithoutThisMacsInstallerSaysSo() throws {
        let release = try Self.latest()
        let result = SoftwareUpdate.result(of: release, installed: ReleaseVersion("0.4.4")!, packageName: "iDisplay-Linux.pkg")
        #expect(result == .newerWithoutPackage(
            ReleaseVersion("0.4.6")!,
            releasePage: URL(string: "https://github.com/MattiaIppoliti/iDisplay/releases/tag/v0.4.6")!
        ))
    }

    @Test func aPlainHTTPDownloadIsRefused() throws {
        let json = Self.latestJSON.replacingOccurrences(
            of: "https://github.com/MattiaIppoliti/iDisplay/releases/download/v0.4.6/iDisplay.pkg",
            with: "http://example.com/iDisplay.pkg"
        )
        let release = try JSONDecoder().decode(GitHubRelease.self, from: Data(json.utf8))
        let result = SoftwareUpdate.result(of: release, installed: ReleaseVersion("0.4.4")!, packageName: "iDisplay.pkg")
        guard case .newerWithoutPackage = result else {
            Issue.record("expected no usable package, got \(result)")
            return
        }
    }

    @Test func aCheckIsDueOnceADay() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        #expect(SoftwareUpdate.isDue(lastCheck: nil, now: now))
        #expect(!SoftwareUpdate.isDue(lastCheck: now.addingTimeInterval(-3600), now: now))
        #expect(SoftwareUpdate.isDue(lastCheck: now.addingTimeInterval(-25 * 3600), now: now))
        // The clock went backwards.
        #expect(SoftwareUpdate.isDue(lastCheck: now.addingTimeInterval(3600), now: now))
    }

    /// A release published an hour after the last check shows up the next
    /// time iDisplay opens, not a day later.
    @Test func everyLaunchChecks() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let anHourAgo = now.addingTimeInterval(-3600)
        #expect(SoftwareUpdate.shouldCheck(atLaunch: true, lastCheck: anHourAgo, now: now))
        #expect(!SoftwareUpdate.shouldCheck(atLaunch: false, lastCheck: anHourAgo, now: now))
        #expect(SoftwareUpdate.shouldCheck(atLaunch: false, lastCheck: now.addingTimeInterval(-25 * 3600), now: now))
    }

    @Test func onlyASHA256DigestIsUsed() {
        let hex = String(repeating: "ab", count: 32)
        #expect(SoftwareUpdate.sha256Hex(fromDigest: "sha256:\(hex.uppercased())") == hex)
        #expect(SoftwareUpdate.sha256Hex(fromDigest: "sha512:\(hex)") == nil)
        #expect(SoftwareUpdate.sha256Hex(fromDigest: "sha256:abc") == nil)
        #expect(SoftwareUpdate.sha256Hex(fromDigest: "sha256:" + String(repeating: "zz", count: 32)) == nil)
        #expect(SoftwareUpdate.sha256Hex(fromDigest: nil) == nil)
    }

    @Test func aPackageMustBeSignedByTheAppsOwnTeam() {
        let signed = """
        Package "iDisplay.pkg":
           Status: signed by a developer certificate issued by Apple for distribution
           Notarization: trusted by the Apple notary service
           Signed with a trusted timestamp on: 2026-12-04 10:00:00 +0000
           Certificate Chain:
            1. Developer ID Installer: Mattia Ippoliti (ABCDE12345)
               Expires: 2031-01-01 00:00:00 +0000
            2. Developer ID Certification Authority
            3. Apple Root CA
        """
        #expect(SoftwareUpdate.packageSignature(signed, matchesTeam: "ABCDE12345"))
        #expect(!SoftwareUpdate.packageSignature(signed, matchesTeam: "ZZZZZ99999"))
        #expect(!SoftwareUpdate.packageSignature("Package \"iDisplay.pkg\":\n   Status: no signature\n", matchesTeam: "ABCDE12345"))
    }

    @MainActor
    @Test func aDevelopmentBuildNeverChecks() throws {
        let defaults = try #require(UserDefaults(suiteName: "SoftwareUpdateTests-\(UUID().uuidString)"))
        let development = SoftwareUpdater(installedVersion: nil, defaults: defaults, log: { _ in })
        #expect(development.state == .unavailable)
        #expect(development.update == nil)

        let packaged = SoftwareUpdater(installedVersion: "0.4.5", defaults: defaults, log: { _ in })
        #expect(packaged.state == .idle)
        #expect(packaged.installedVersion == ReleaseVersion("0.4.5"))
        #expect(packaged.checksAutomatically)
        packaged.checksAutomatically = false
        #expect(!SoftwareUpdater(installedVersion: "0.4.5", defaults: defaults, log: { _ in }).checksAutomatically)
    }

    /// update.json as scripts/update-manifest writes it decodes as a release,
    /// so the check needs no API request.
    @Test func theUpdateManifestReadsAsARelease() throws {
        let json = """
        {
          "tag_name": "v0.4.10",
          "html_url": "https://github.com/MattiaIppoliti/iDisplay/releases/tag/v0.4.10",
          "body": "Notes",
          "draft": false,
          "prerelease": false,
          "assets": [
            {
              "name": "\(SoftwareUpdate.packageName)",
              "size": 1722643,
              "digest": "sha256:450db46e0821cd9c589a2d5d6b3053406a960e14c3b41bede2d608fd566b6052",
              "browser_download_url": "https://github.com/MattiaIppoliti/iDisplay/releases/download/v0.4.10/\(SoftwareUpdate.packageName)"
            }
          ]
        }
        """
        let release = try JSONDecoder().decode(GitHubRelease.self, from: Data(json.utf8))
        guard case .available(let update) = SoftwareUpdate.result(
            of: release, installed: ReleaseVersion(major: 0, minor: 4, patch: 9)
        ) else {
            Issue.record("expected v0.4.10 to be offered")
            return
        }
        #expect(update.version == ReleaseVersion(major: 0, minor: 4, patch: 10))
        #expect(update.sha256 == "450db46e0821cd9c589a2d5d6b3053406a960e14c3b41bede2d608fd566b6052")
        #expect(SoftwareUpdate.manifestURL.host == "github.com")
    }

    // MARK: Fixture

    private static func latest() throws -> GitHubRelease {
        try JSONDecoder().decode(GitHubRelease.self, from: Data(latestJSON.utf8))
    }

    /// Trimmed from api.github.com/repos/MattiaIppoliti/iDisplay/releases/latest.
    private static let latestJSON = """
    {
      "html_url": "https://github.com/MattiaIppoliti/iDisplay/releases/tag/v0.4.6",
      "tag_name": "v0.4.6",
      "name": "iDisplay v0.4.6",
      "draft": false,
      "prerelease": false,
      "assets": [
        {
          "name": "iDisplay.pkg",
          "content_type": "application/octet-stream",
          "size": 1130000,
          "digest": "sha256:73a4a3c3f1faca91318c5bae5bb3b1c3c55573dfed169db566f3276c7d0ecd5e",
          "browser_download_url": "https://github.com/MattiaIppoliti/iDisplay/releases/download/v0.4.6/iDisplay.pkg"
        },
        {
          "name": "iDisplay-Apple-Silicon.pkg",
          "size": 850271,
          "digest": "sha256:cfb6abea7ad00e7bee758ffa227d7a314d64af483723597f099a0f5999d21e01",
          "browser_download_url": "https://github.com/MattiaIppoliti/iDisplay/releases/download/v0.4.6/iDisplay-Apple-Silicon.pkg"
        },
        {
          "name": "iDisplay-Intel.pkg",
          "size": 1260000,
          "digest": null,
          "browser_download_url": "https://github.com/MattiaIppoliti/iDisplay/releases/download/v0.4.6/iDisplay-Intel.pkg"
        }
      ],
      "body": "Fixes.\\n"
    }
    """
}
