import AppKit
import CryptoKit
import Foundation
import Security

/// Looks for a newer iDisplay release on GitHub, downloads the installer
/// for this kind of Mac and runs it.
///
/// The package's preinstall script stops this controller, so the install
/// runs in a detached /bin/sh that outlives it: osascript asks for an
/// administrator password and runs /usr/sbin/installer, then the shell
/// opens the new /Applications/iDisplay.app.
@MainActor
final class SoftwareUpdater: ObservableObject {
    enum State: Equatable {
        /// A development build has no version to compare.
        case unavailable
        case idle
        case checking
        case upToDate
        case available(AvailableUpdate)
        case newerWithoutPackage(ReleaseVersion, releasePage: URL)
        case downloading(AvailableUpdate)
        case installing(AvailableUpdate)
        /// The update is kept so "Try Again" can install it without a new
        /// check; nil when the check itself failed.
        case failed(String, AvailableUpdate?)
    }

    @Published private(set) var state: State
    @Published private(set) var lastCheck: Date?
    @Published var checksAutomatically: Bool {
        didSet { defaults.set(checksAutomatically, forKey: Keys.automatic) }
    }

    let installedVersion: ReleaseVersion?
    private let defaults: UserDefaults
    private let log: (String) -> Void
    private var timer: Timer?

    /// Where both installers put the app.
    static let installedApp = URL(fileURLWithPath: "/Applications/iDisplay.app")

    private enum Keys {
        static let automatic = "SoftwareUpdateChecksAutomatically"
        static let lastCheck = "SoftwareUpdateLastCheck"
    }

    init(installedVersion: String?, defaults: UserDefaults = .standard, log: @escaping (String) -> Void) {
        self.installedVersion = installedVersion.flatMap(ReleaseVersion.init)
        self.defaults = defaults
        self.log = log
        checksAutomatically = defaults.object(forKey: Keys.automatic) as? Bool ?? true
        lastCheck = defaults.object(forKey: Keys.lastCheck) as? Date
        state = self.installedVersion == nil ? .unavailable : .idle
    }

    deinit {
        timer?.invalidate()
    }

    /// Checks shortly after launch, then looks again every hour whether a
    /// daily check has become due.
    func start() {
        guard installedVersion != nil, timer == nil else { return }
        // At login the network may not be up yet.
        DispatchQueue.main.asyncAfter(deadline: .now() + 15) { [weak self] in
            self?.checkIfDue(atLaunch: true)
        }
        timer = Timer.scheduledTimer(withTimeInterval: 60 * 60, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.checkIfDue() }
        }
    }

    var update: AvailableUpdate? {
        switch state {
        case .available(let update), .downloading(let update), .installing(let update):
            return update
        case .failed(_, let update):
            return update
        default:
            return nil
        }
    }

    var isBusy: Bool {
        switch state {
        case .checking, .downloading, .installing: return true
        default: return false
        }
    }

    func checkNow() {
        Task { await check(userInitiated: true) }
    }

    func install() {
        guard let update, !isBusy else { return }
        Task { await downloadAndInstall(update) }
    }

    func openReleasePage() {
        let page: URL?
        switch state {
        case .newerWithoutPackage(_, let releasePage): page = releasePage
        default: page = update?.releasePage
        }
        NSWorkspace.shared.open(page ?? URL(string: "https://github.com/MattiaIppoliti/iDisplay/releases/latest")!)
    }

    // MARK: Checking

    private func checkIfDue(atLaunch: Bool = false) {
        guard checksAutomatically,
              SoftwareUpdate.shouldCheck(atLaunch: atLaunch, lastCheck: lastCheck, now: Date()) else { return }
        Task { await check(userInitiated: false) }
    }

    private func check(userInitiated: Bool) async {
        guard let installedVersion, !isBusy else { return }
        let before = state
        // A background check leaves a found update on screen while it runs.
        if userInitiated || update == nil { state = .checking }

        do {
            let result = try await fetchLatest(installed: installedVersion)
            let now = Date()
            lastCheck = now
            defaults.set(now, forKey: Keys.lastCheck)
            switch result {
            case .upToDate:
                state = .upToDate
            case .available(let update):
                log("software update: \(update.version) is available (installed \(installedVersion))")
                state = .available(update)
            case .newerWithoutPackage(let version, let page):
                log("software update: \(version) has no \(SoftwareUpdate.packageName)")
                state = .newerWithoutPackage(version, releasePage: page)
            }
        } catch {
            log("software update: check failed: \(error.localizedDescription)")
            if userInitiated {
                state = .failed("Could not check for updates: \(error.localizedDescription)", nil)
            } else {
                state = before == .checking ? .idle : before
            }
        }
    }

    private func fetchLatest(installed: ReleaseVersion) async throws -> UpdateCheckResult {
        if let release = try? await fetchManifest(installed: installed) {
            return SoftwareUpdate.result(of: release, installed: installed)
        }
        return try await fetchFromAPI(installed: installed)
    }

    /// nil when the latest release has no update.json (v0.4.9 and older) or
    /// the download fails; the API is asked then.
    private func fetchManifest(installed: ReleaseVersion) async throws -> GitHubRelease? {
        var request = URLRequest(
            url: SoftwareUpdate.manifestURL,
            cachePolicy: .reloadIgnoringLocalCacheData,
            timeoutInterval: 20
        )
        request.setValue("iDisplay/\(installed)", forHTTPHeaderField: "User-Agent")
        let (data, response) = try await URLSession.shared.data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { return nil }
        return try JSONDecoder().decode(GitHubRelease.self, from: data)
    }

    private func fetchFromAPI(installed: ReleaseVersion) async throws -> UpdateCheckResult {
        var request = URLRequest(
            url: SoftwareUpdate.latestReleaseURL,
            cachePolicy: .reloadIgnoringLocalCacheData,
            timeoutInterval: 20
        )
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("2022-11-28", forHTTPHeaderField: "X-GitHub-Api-Version")
        // GitHub refuses API requests without a User-Agent.
        request.setValue("iDisplay/\(installed)", forHTTPHeaderField: "User-Agent")

        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw UpdateError.badResponse }
        // No published release at all.
        if http.statusCode == 404 { return .upToDate }
        guard http.statusCode == 200 else { throw UpdateError.http(http.statusCode) }
        let release = try JSONDecoder().decode(GitHubRelease.self, from: data)
        return SoftwareUpdate.result(of: release, installed: installed)
    }

    // MARK: Installing

    private func downloadAndInstall(_ update: AvailableUpdate) async {
        state = .downloading(update)
        do {
            let package = try await download(update)
            try verify(package, update)
            state = .installing(update)
            try runInstaller(package, update)
        } catch {
            log("software update: \(update.version) failed: \(error.localizedDescription)")
            state = .failed(error.localizedDescription, update)
        }
    }

    private var workDirectory: URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("iDisplay-Update", isDirectory: true)
    }

    private func download(_ update: AvailableUpdate) async throws -> URL {
        log("software update: downloading \(update.packageURL.absoluteString)")
        var request = URLRequest(url: update.packageURL, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 60)
        request.setValue("iDisplay/\(installedVersion?.description ?? "dev")", forHTTPHeaderField: "User-Agent")
        let (downloaded, response) = try await URLSession.shared.download(for: request)
        defer { try? FileManager.default.removeItem(at: downloaded) }
        if let http = response as? HTTPURLResponse, http.statusCode != 200 {
            throw UpdateError.http(http.statusCode)
        }

        let directory = workDirectory
        let fileManager = FileManager.default
        try? fileManager.removeItem(at: directory)
        try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
        let package = directory.appendingPathComponent(update.packageName)
        try fileManager.moveItem(at: downloaded, to: package)
        return package
    }

    private func verify(_ package: URL, _ update: AvailableUpdate) throws {
        let data = try Data(contentsOf: package)
        guard data.count == update.packageSize else {
            throw UpdateError.verification("the download is \(data.count) bytes, the release lists \(update.packageSize)")
        }
        // Every flat package is a xar archive.
        guard data.starts(with: Array("xar!".utf8)) else {
            throw UpdateError.verification("\(update.packageName) is not an installer package")
        }
        if let expected = update.sha256 {
            let actual = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
            guard actual == expected else {
                throw UpdateError.verification("its SHA-256 does not match the release")
            }
        } else {
            log("software update: the release lists no SHA-256 for \(update.packageName)")
        }

        // A Developer ID build only installs a package from the same team.
        if let team = Self.runningTeamID() {
            let report = try Self.run("/usr/sbin/pkgutil", ["--check-signature", package.path])
            guard report.status == 0, SoftwareUpdate.packageSignature(report.output, matchesTeam: team) else {
                throw UpdateError.verification("the package is not signed by team \(team)")
            }
        }
        log("software update: verified \(update.packageName) \(update.version)")
    }

    /// Runs as the user. Arguments: package, prompt, app, controller pid,
    /// error file.
    private static let installScript = """
    /usr/bin/osascript \\
        -e 'on run argv' \\
        -e 'do shell script "/usr/sbin/installer -pkg " & quoted form of (item 1 of argv) & " -target /" with prompt (item 2 of argv) with administrator privileges' \\
        -e 'end run' \\
        "$1" "$2" >/dev/null 2>"$5" || exit 1
    # The package's preinstall already sent this controller SIGTERM. Wait
    # until it is gone so open starts the new copy instead of finding the
    # old one.
    /bin/kill -TERM "$4" 2>/dev/null
    i=0
    while /bin/kill -0 "$4" 2>/dev/null && [ "$i" -lt 50 ]; do
        /bin/sleep 0.2
        i=$((i + 1))
    done
    /usr/bin/open "$3"
    """

    private func runInstaller(_ package: URL, _ update: AvailableUpdate) throws {
        let errors = workDirectory.appendingPathComponent("installer-errors.txt")
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = [
            "-c", Self.installScript, "idisplay-update",
            package.path,
            "iDisplay wants to install version \(update.version).",
            Self.installedApp.path,
            String(getpid()),
            errors.path,
        ]
        // No pipes back to this process: it is killed halfway through, and a
        // write to a pipe nobody reads would stop the shell with SIGPIPE
        // before it reopens the app.
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        process.terminationHandler = { [weak self] process in
            let status = process.terminationStatus
            Task { @MainActor in self?.installerFailed(status: status, update: update, errors: errors) }
        }
        log("software update: installing \(update.version)")
        try process.run()
    }

    /// The shell only exits while this controller still runs when the
    /// password prompt was cancelled or the install failed.
    private func installerFailed(status: Int32, update: AvailableUpdate, errors: URL) {
        let text = (try? String(contentsOf: errors, encoding: .utf8))?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if text.contains("(-128)") {
            log("software update: install of \(update.version) cancelled")
            state = .available(update)
            return
        }
        // Installed, but this process outlived the preinstall's SIGTERM and
        // the shell's own: the new app is on disk and this one is stale.
        if status == 0 {
            log("software update: \(update.version) installed while the old controller kept running")
            state = .failed("iDisplay \(update.version) is installed. Quit iDisplay and open it again to use it", nil)
            return
        }
        log("software update: installer exited \(status): \(text)")
        let reason = text.isEmpty ? "the installer exited with status \(status)" : String(text.suffix(300))
        state = .failed("Could not install \(update.version): \(reason)", update)
    }

    // MARK: Helpers

    private static func runningTeamID() -> String? {
        var code: SecCode?
        guard SecCodeCopySelf([], &code) == errSecSuccess, let code else { return nil }
        var staticCode: SecStaticCode?
        guard SecCodeCopyStaticCode(code, [], &staticCode) == errSecSuccess, let staticCode else { return nil }
        var info: CFDictionary?
        guard SecCodeCopySigningInformation(staticCode, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess,
              let info = info as? [String: Any] else { return nil }
        return info[kSecCodeInfoTeamIdentifier as String] as? String
    }

    private static func run(_ tool: String, _ arguments: [String]) throws -> (status: Int32, output: String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: tool)
        process.arguments = arguments
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        try process.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return (process.terminationStatus, String(decoding: data, as: UTF8.self))
    }
}

enum UpdateError: LocalizedError {
    case badResponse
    case http(Int)
    case verification(String)

    var errorDescription: String? {
        switch self {
        case .badResponse:
            return "GitHub sent an unexpected response"
        case .http(403), .http(429):
            return "GitHub is limiting update checks from this network; try again in an hour"
        case .http(let code):
            return "GitHub answered with HTTP \(code)"
        case .verification(let reason):
            return "The download was rejected: \(reason)"
        }
    }
}
