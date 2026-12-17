import AppKit
import Darwin
import Observation

struct NativeUpdateReadyPresentation {
    let version: String
    let build: Int
    let notes: String

    init(version: String, build: Int, releaseNotes: String) {
        self.version = version
        self.build = build
        notes = boundedUpdateNotes(releaseNotes)
    }

    var accessibilityLabel: String { "Update ready: Fusion \(version)" }
    var title: String { "Fusion \(version) is ready" }
}

struct NativeUpdateAvailablePresentation {
    let version: String
    let notes: String

    init(_ manifest: NativeUpdateManifest) {
        version = manifest.version
        notes = boundedUpdateNotes(manifest.releaseNotes)
    }

    var title: String { "Fusion \(version) is available" }
}

private func boundedUpdateNotes(_ releaseNotes: String) -> String {
    let lines = releaseNotes.trimmingCharacters(in: .whitespacesAndNewlines)
        .split(maxSplits: 3, omittingEmptySubsequences: false, whereSeparator: \.isNewline)
    return String(lines.prefix(3).joined(separator: "\n").prefix(300))
}

struct NativeUpdateDownloadProgress {
    let receivedBytes: Int64
    let totalBytes: Int64

    var percent: Int { Int(receivedBytes * 100 / totalBytes) }

    var label: String {
        let received = ByteCountFormatter.string(fromByteCount: receivedBytes, countStyle: .file)
        let total = ByteCountFormatter.string(fromByteCount: totalBytes, countStyle: .file)
        return "Downloading update… \(percent)% · \(received) of \(total)"
    }
}

/// Internal timing dependency for the automatic update schedule.
@MainActor
struct NativeUpdateClock {
    var now: () -> Date = { Date() }
    var sleep: (TimeInterval) async throws -> Void = { seconds in
        try await Task.sleep(for: .seconds(seconds))
    }
    var interval: TimeInterval = 21_600
}

@MainActor @Observable
final class NativeUpdateController {
    static let shared = NativeUpdateController()
    private static let automaticKey = "fusion.native.updates.automatic"
    // Older builds stored attempt start times in lastCheck. Those values do
    // not establish that a check succeeded.
    private static let lastCheckKey = "fusion.native.updates.lastSuccessfulCheck"
    private static let retryCheckKey = "fusion.native.updates.retryPending"
    private static let retryAfterKey = "fusion.native.updates.retryAfter"
    private static let failureCountKey = "fusion.native.updates.failureCount"
    static func productionFeedURL(in bundle: Bundle = .main) -> URL? {
        guard let raw = bundle.object(forInfoDictionaryKey: "FusionUpdateFeedURL") as? String,
              raw.rangeOfCharacter(from: .whitespacesAndNewlines) == nil,
              !raw.contains("%"), !raw.contains("/./"), !raw.contains("/../"),
              let url = URL(string: raw), url.scheme == "https",
              let host = url.host,
              host.range(of: #"\A[A-Za-z0-9.-]+\z"#, options: .regularExpression) != nil,
              url.port != 0, url.query == nil, NativeUpdateFeed.isAllowedURL(url),
              Self.isGiteaDiscoveryURL(url) ||
              url.path.range(of: #"\A/(?:[A-Za-z0-9_.-]+/)*[A-Za-z0-9_.-]+\.json\z"#,
                             options: .regularExpression) != nil else { return nil }
        return url
    }

    private static func isGiteaDiscoveryURL(_ url: URL) -> Bool {
        url.path.range(of: #"\A/api/v1/repos/[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+/releases/latest\z"#,
                       options: .regularExpression) != nil
    }

    static func directDMGURL(for manifest: NativeUpdateManifest, feedURL: URL) -> URL {
        feedURL.deletingLastPathComponent().appendingPathComponent("Fusion-\(manifest.version).dmg")
    }

    enum CheckProgress {
        case checking, downloading, verifying

        var label: String {
            switch self {
            case .checking: "Checking for updates…"
            case .downloading: "Downloading update…"
            case .verifying: "Verifying…"
            }
        }
    }

    private(set) var checkProgress: CheckProgress?
    var isChecking: Bool { checkProgress != nil }
    private(set) var availablePresentation: NativeUpdateAvailablePresentation?
    private(set) var downloadProgress: NativeUpdateDownloadProgress?
    private(set) var status: String?
    private var manualInstall: NativeUpdateProblem?
    private var restartFailure: NativeUpdateProblem?
    var updateProblem: NativeUpdateProblem? { restartFailure ?? manualInstall }
    private(set) var readyVersion: String?
    private(set) var releaseNotes: String?
    var readyPresentation: NativeUpdateReadyPresentation? {
        guard let readyVersion, let staged else { return nil }
        return NativeUpdateReadyPresentation(version: readyVersion,
            build: staged.manifest.build, releaseNotes: releaseNotes ?? "")
    }
    @ObservationIgnored private var installedUpdateNotice: String?
    private(set) var lastCheck: Date?
    private(set) var isRestartPending = false
    var canRestartToUpdate: Bool { staged != nil && !isRestartPending && !isChecking }
    var checksAutomatically: Bool {
        didSet {
            defaults.set(checksAutomatically, forKey: Self.automaticKey)
            scheduleAutomaticCheck()
        }
    }
    var installedVersion: String {
        "\(Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "Unknown") (\(currentBuild))"
    }

    @ObservationIgnored private let clock: NativeUpdateClock
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let feed: NativeUpdateFeed
    @ObservationIgnored private let feedURL: URL?
    @ObservationIgnored private let enforcesDirectFeedBinding: Bool
    @ObservationIgnored private let installedAppURL: URL
    @ObservationIgnored private let stagingParent: URL?
    @ObservationIgnored private let updaterScript: URL?
    @ObservationIgnored private let resultProfile: URL?
    @ObservationIgnored private let currentBuild: Int
    @ObservationIgnored private let terminate: @MainActor () -> Void
    @ObservationIgnored private var staged: Staged?
    @ObservationIgnored private var downloadTask: Task<Void, Error>?
    @ObservationIgnored private var didStartHandoff = false
    @ObservationIgnored private var didStartAutomaticChecks = false
    @ObservationIgnored private var didAttemptCheck = false
    @ObservationIgnored private var automaticTask: Task<Void, Never>?
    @ObservationIgnored private var automaticTimerID: UUID?

    private static var bundleBuild: Int {
        Int(Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "") ?? 0
    }

    func takeInstalledUpdateNotice() -> String? {
        defer { installedUpdateNotice = nil }
        return installedUpdateNotice
    }

    func dismissUpdateProblem() {
        if restartFailure != nil { restartFailure = nil }
        else { manualInstall = nil }
    }

    private func consumeRestartTarget(profile: URL?, version: String?) {
        switch NativeUpdateRestartResult.consume(defaults: defaults, profile: profile, version: version, build: currentBuild) {
        case .installed(let version, let build): installedUpdateNotice = "Updated to \(version) (\(build))"
        case .failed(let problem): restartFailure = problem
        case nil: break
        }
    }

    private init() {
        let defaults = UserDefaults.standard
        self.defaults = defaults
        clock = NativeUpdateClock()
        currentBuild = Self.bundleBuild
        checksAutomatically = defaults.object(forKey: Self.automaticKey) as? Bool ?? true
        lastCheck = defaults.object(forKey: Self.lastCheckKey) as? Date
        feed = NativeUpdateFeed()
        let packagedScript = Bundle.main.resourceURL?.appendingPathComponent("Updater/script/update_candidate.sh")
#if FUSION_RELEASE_BUILD || FUSION_QA_DEVICE_LINK
        let selectedScript = packagedScript
#else
        let selectedScript = packagedScript.flatMap { FileManager.default.fileExists(atPath: $0.path) ? $0 : nil }
            ?? Bundle.module.url(forResource: "update_candidate", withExtension: "sh", subdirectory: "Updater/script")
#endif
        let temp = Self.physicalFileURL(FileManager.default.temporaryDirectory.path)
        let profilePath = "Library/Application Support/com.obsidian-raven.fusion.mac.dev"
#if FUSION_QA_PROFILE && !FUSION_RELEASE_BUILD
        func qaValue(_ name: String) -> String? { getenv(name).map { String(cString: $0) } }
        let qaRoot = qaValue("FUSION_UPDATE_QA_WORK_ROOT").flatMap(Self.physicalFileURL)
        let qaApp = qaValue("FUSION_UPDATE_QA_INSTALLED_APP").flatMap(Self.physicalFileURL)
        let qaScript = qaValue("FUSION_UPDATE_QA_UPDATER_SCRIPT").flatMap(Self.physicalFileURL)
        let qaRootAttributes = qaRoot.flatMap { try? FileManager.default.attributesOfItem(atPath: $0.path) }
        let isolated = qaRoot?.path.hasPrefix("/private/tmp/m113-fixture-") == true
            && (qaRootAttributes?[.posixPermissions] as? NSNumber)?.intValue == 0o700
            && (qaRootAttributes?[.ownerAccountID] as? NSNumber)?.intValue == Int(getuid())
            && qaApp?.path.hasPrefix((qaRoot?.path ?? "") + "/") == true
            && qaScript?.path.hasPrefix((qaRoot?.path ?? "") + "/") == true
        feedURL = isolated ? qaValue("FUSION_UPDATE_QA_FEED_URL").flatMap(URL.init(string:)) : nil
        enforcesDirectFeedBinding = false
        installedAppURL = isolated ? qaApp! : Bundle.main.bundleURL
        stagingParent = isolated ? qaRoot : temp
        updaterScript = isolated ? qaScript : selectedScript
        resultProfile = isolated ? qaRoot?.appendingPathComponent("home").appendingPathComponent(profilePath) : nil
#else
        feedURL = Self.productionFeedURL()
        enforcesDirectFeedBinding = true
        installedAppURL = Bundle.main.bundleURL
        stagingParent = temp
        updaterScript = selectedScript
        resultProfile = URL(filePath: NSHomeDirectory()).appendingPathComponent(profilePath)
#endif
        terminate = { NSApp.terminate(nil) }
        consumeRestartTarget(profile: resultProfile,
            version: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String)
    }

#if DEBUG && !FUSION_RELEASE_BUILD
    init(feed: NativeUpdateFeed, feedURL: URL?, installedAppURL: URL, stagingParent: URL,
         updaterScript: URL?, defaults: UserDefaults, currentBuild: Int? = nil,
         clock: NativeUpdateClock? = nil, enforcesDirectFeedBinding: Bool = false,
         resultProfile: URL? = nil, currentVersion: String? = nil,
         terminate: @escaping @MainActor () -> Void) {
        self.clock = clock ?? NativeUpdateClock()
        self.feed = feed
        self.feedURL = feedURL
        self.enforcesDirectFeedBinding = enforcesDirectFeedBinding
        self.installedAppURL = installedAppURL
        self.stagingParent = stagingParent
        self.updaterScript = updaterScript
        self.resultProfile = resultProfile
        self.defaults = defaults
        self.currentBuild = currentBuild ?? Self.bundleBuild
        self.terminate = terminate
        checksAutomatically = defaults.object(forKey: Self.automaticKey) as? Bool ?? true
        lastCheck = defaults.object(forKey: Self.lastCheckKey) as? Date
        consumeRestartTarget(profile: resultProfile, version: currentVersion)
    }

    func stageForTesting(_ manifest: NativeUpdateManifest, in workDir: URL) {
        staged = Staged(manifest: manifest, workDir: workDir)
        readyVersion = manifest.version
        releaseNotes = manifest.releaseNotes
    }
#endif

    /// Once per application lifetime, even when multiple windows attach their tasks.
    /// Relaunch is a fresh check, but never bypasses a persisted outage deadline.
    func startAutomaticChecks() async {
        guard !didStartAutomaticChecks else { return }
        didStartAutomaticChecks = true
        if checksAutomatically, !didAttemptCheck, retryAfter.map({ $0 <= clock.now() }) ?? true {
            await checkNow()
        }
        scheduleAutomaticCheck()
    }

    private var retryAfter: Date? { defaults.object(forKey: Self.retryAfterKey) as? Date }

    private func cancelAutomaticTimer() {
        automaticTimerID = nil
        automaticTask?.cancel()
        automaticTask = nil
    }

    /// Completion-relative scheduling also covers app-inactive time. The callback
    /// rechecks wall time after sleeping so activation and timer delivery agree.
    private func scheduleAutomaticCheck() {
        cancelAutomaticTimer()
        guard didStartAutomaticChecks, checksAutomatically, !isChecking, !isRestartPending else { return }
        let deadline: Date
        if let retryAfter {
            deadline = retryAfter
        } else if defaults.bool(forKey: Self.retryCheckKey) {
            deadline = clock.now() // A legacy or interrupted check has no completed-failure deadline.
        } else {
            deadline = lastCheck?.addingTimeInterval(clock.interval) ?? clock.now()
        }
        let timerID = UUID()
        automaticTimerID = timerID
        automaticTask = Task { [weak self, clock] in
            do { try await clock.sleep(max(0, deadline.timeIntervalSince(clock.now()))) } catch { return }
            guard !Task.isCancelled, let self, self.automaticTimerID == timerID else { return }
            self.automaticTask = nil
            self.automaticTimerID = nil
            await self.checkIfDue()
            if self.automaticTimerID == nil { self.scheduleAutomaticCheck() }
        }
    }

    deinit { automaticTask?.cancel() }

    func checkIfDue() async {
        guard checksAutomatically, !isChecking, !isRestartPending else { return }
        let now = clock.now()
        if let retryAfter {
            guard now >= retryAfter else { return }
        } else {
            let due = lastCheck.map { now.timeIntervalSince($0) >= clock.interval } ?? true
            guard due || defaults.bool(forKey: Self.retryCheckKey) else { return }
        }
        await checkNow()
    }

    func checkNow() async {
        guard !isChecking, !isRestartPending else { return }
        didAttemptCheck = true
        cancelAutomaticTimer()
        checkProgress = .checking
        var succeeded = false
        defer {
            checkProgress = nil
            if !succeeded { recordFailedCheck() }
            scheduleAutomaticCheck()
        }
        status = nil
        availablePresentation = nil
        defaults.set(true, forKey: Self.retryCheckKey)
        guard let feedURL else {
            status = "Updates are not available yet."
            return
        }
        do {
            let manifest = if Self.isGiteaDiscoveryURL(feedURL) {
                try await feed.giteaManifest(at: feedURL)
            } else {
                try await feed.manifest(at: feedURL)
            }
            try Task.checkCancellation()
            if enforcesDirectFeedBinding && !Self.isGiteaDiscoveryURL(feedURL) &&
                NativeUpdateFeed.GitHubRelease(feedURL: feedURL) == nil {
                guard manifest.dmgURL == Self.directDMGURL(for: manifest, feedURL: feedURL) else {
                    throw NativeUpdateFeedError.invalidManifest
                }
            }
            guard manifest.isEligible(currentBuild: currentBuild,
                macOSVersion: ProcessInfo.processInfo.operatingSystemVersion) else {
                clearStaged()
                manualInstall = nil
                status = "Fusion is up to date."
                succeeded = true
                recordSuccessfulCheck()
                return
            }
            if let issue = restartPreflightIssue {
                requireManualInstall(for: manifest, because: issue)
                succeeded = true
                recordSuccessfulCheck()
                return
            }
            manualInstall = nil
            if staged?.manifest.build == manifest.build,
               staged?.manifest.version == manifest.version,
               staged?.manifest.dmgSHA256 == manifest.dmgSHA256 {
                succeeded = true
                recordSuccessfulCheck()
                return
            }
            availablePresentation = NativeUpdateAvailablePresentation(manifest)
            guard let updaterScript, FileManager.default.isReadableFile(atPath: updaterScript.path) else {
                offerDownload(for: manifest, message: "The installed updater is unavailable.")
                return
            }
            guard let stagingParent else { throw UpdateError.stagingUnavailable }
            let workDir = stagingParent.appendingPathComponent("fusion-update-\(UUID().uuidString)", isDirectory: true)
            var created = false
            do {
                guard !FileManager.default.fileExists(atPath: workDir.path) else { throw UpdateError.stagingUnavailable }
                try FileManager.default.createDirectory(at: workDir, withIntermediateDirectories: false,
                    attributes: [.posixPermissions: 0o700])
                created = true
                checkProgress = .downloading
                try await download(manifest, to: workDir.appendingPathComponent("update.dmg"))
                try Task.checkCancellation()
                checkProgress = .verifying
                try await Self.verify(script: updaterScript, workDir: workDir, manifest: manifest)
                try Task.checkCancellation()
                if let issue = restartPreflightIssue {
                    Self.discard(workDir)
                    requireManualInstall(for: manifest, because: issue)
                    succeeded = true
                    recordSuccessfulCheck()
                    return
                }
                let prior = staged
                staged = Staged(manifest: manifest, workDir: workDir)
                readyVersion = manifest.version
                releaseNotes = manifest.releaseNotes
                availablePresentation = nil
                succeeded = true
                recordSuccessfulCheck()
                if let prior { Self.discard(prior.workDir) }
            } catch {
                if created, error as? UpdateError != .mountedStage { Self.discard(workDir) }
                if error as? UpdateError == .verificationFailed {
                    if let issue = restartPreflightIssue { requireManualInstall(for: manifest, because: issue) }
                    else { offerDownload(for: manifest, message: "Fusion couldn't verify the update.") }
                    return
                }
                throw error
            }
        } catch {
            guard !Task.isCancelled else { return }
            if error is CancellationError {
                status = "Download cancelled."
                return
            }
            clearStaged()
            if error as? NativeUpdateFeedError == .releaseUnavailable {
                status = "Updates are not available yet."
            } else if error as? UpdateError == .mountedStage {
                status = "Update verification could not detach its disk image. The private staging folder was kept."
            } else if checkProgress == .downloading {
                let networkError = (error as? URLError)?.code
                let interrupted = error as? NativeUpdateFeedError == .downloadInterrupted ||
                    networkError == .networkConnectionLost || networkError == .timedOut
                status = interrupted
                    ? "The download stopped before it finished. Try again."
                    : "Couldn't download the update. Try again."
            } else {
                status = "Couldn't check for updates. Try again later."
            }
        }
    }

    func cancelDownload() {
        guard checkProgress == .downloading else { return }
        downloadTask?.cancel()
    }

    private func download(_ manifest: NativeUpdateManifest, to destination: URL) async throws {
        downloadProgress = .init(receivedBytes: 0, totalBytes: manifest.dmgSize)
        let publishProgress: @Sendable (Int64) async -> Void = { [weak self] received in
            await self?.noteDownloadProgress(received, total: manifest.dmgSize)
        }
        let github = feedURL.flatMap(NativeUpdateFeed.GitHubRelease.init(feedURL:))
        let task = Task { [feed] in
            try await feed.download(manifest, to: destination, github: github, progress: publishProgress)
        }
        downloadTask = task
        defer { downloadTask = nil; downloadProgress = nil }
        do {
            try await withTaskCancellationHandler {
                try await task.value
            } onCancel: {
                task.cancel()
            }
        } catch {
            if task.isCancelled { throw CancellationError() }
            throw error
        }
        if task.isCancelled { throw CancellationError() }
    }

    private func noteDownloadProgress(_ received: Int64, total: Int64) {
        downloadProgress = .init(receivedBytes: received, totalBytes: total)
    }

    private func recordSuccessfulCheck() {
        let completedAt = clock.now()
        lastCheck = completedAt
        defaults.set(completedAt, forKey: Self.lastCheckKey)
        defaults.removeObject(forKey: Self.retryCheckKey)
        defaults.removeObject(forKey: Self.retryAfterKey)
        defaults.removeObject(forKey: Self.failureCountKey)
    }

    private func recordFailedCheck() {
        // Persist across relaunch/toggles; saturate before incrementing to avoid overflow.
        let failures = min(3, max(0, defaults.integer(forKey: Self.failureCountKey))) + 1
        let multiplier: Double = [1, 2, 4, 6][failures - 1]
        defaults.set(failures, forKey: Self.failureCountKey)
        // Outage backoff remains hourly, independent of the successful-check cadence.
        defaults.set(clock.now().addingTimeInterval(3_600 * multiplier), forKey: Self.retryAfterKey)
    }

    func restartToUpdate() {
        guard canRestartToUpdate, recheckStagedInstallation() else { return }
        isRestartPending = true
        cancelAutomaticTimer()
        status = nil
        terminate()
    }

    func terminationWasRejected(reason: String? = nil) {
        guard isRestartPending else { return }
        isRestartPending = false
        if status == nil, manualInstall == nil { status = reason ?? "Restart was cancelled. Try again when you’re ready." }
        scheduleAutomaticCheck()
    }

    /// The quit coordinator calls this once after all participants drain, immediately before its accepted AppKit reply.
    func prepareAcceptedRestart() -> Bool {
        guard isRestartPending else { return true }
        guard !didStartHandoff, let staged, recheckStagedInstallation() else { return false }
        guard let updaterScript, FileManager.default.isReadableFile(atPath: updaterScript.path) else {
            status = "Update could not start. The installed updater is unavailable."
            return false
        }
        let attempt = UUID().uuidString.lowercased()
        do {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/bin/bash")
            process.arguments = [updaterScript.path, "--apply", staged.workDir.path,
                staged.manifest.version, String(staged.manifest.build),
                String(ProcessInfo.processInfo.processIdentifier), attempt]
            process.environment = Self.updaterEnvironment
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            defaults.set(["version": staged.manifest.version, "build": staged.manifest.build, "attempt": attempt],
                         forKey: NativeUpdateRestartResult.targetKey)
            guard defaults.synchronize() else { throw UpdateError.stagingUnavailable }
            try process.run()
            didStartHandoff = true
            return true
        } catch {
            defaults.removeObject(forKey: NativeUpdateRestartResult.targetKey)
            status = "Update could not start. Try restarting again."
            return false
        }
    }

    @discardableResult
    func recheckStagedInstallation() -> Bool {
        guard let staged else { return false }
        guard let issue = restartPreflightIssue else { return true }
        requireManualInstall(for: staged.manifest, because: issue)
        return false
    }

    private func requireManualInstall(for manifest: NativeUpdateManifest, because issue: NativeUpdateFailureReason) {
        let message = switch issue {
        case .permission: "Fusion can't update itself on this Mac (no permission to replace the app)."
        case .quarantine: "macOS opened Fusion from a temporary location. Open it from Applications to update."
        case .profile: "Fusion couldn't prepare its local update files."
        default: "Open Fusion from Applications to update."
        }
        offerDownload(for: manifest, message: message)
    }

    private func offerDownload(for manifest: NativeUpdateManifest, message: String) {
        clearStaged()
        status = nil
        availablePresentation = NativeUpdateAvailablePresentation(manifest)
        manualInstall = NativeUpdateProblem(message, version: manifest.version, build: manifest.build)
    }

    private func clearStaged() {
        let prior = staged
        staged = nil
        readyVersion = nil
        releaseNotes = nil
        if let prior { Self.discard(prior.workDir) }
    }

    private var restartPreflightIssue: NativeUpdateFailureReason? {
#if DEBUG && !FUSION_RELEASE_BUILD
        let issue = Self.replacementIssue(at: installedAppURL)
#else
        let issue = Self.replacementIssue(at: installedAppURL, requiredPath: "/Applications/Fusion.app")
#endif
        if let issue { return issue }
        if let resultProfile, !NativeUpdateRestartResult.canPrepare(in: resultProfile) { return .profile }
        return nil
    }

    static func replacementIssue(at app: URL, requiredPath: String? = nil) -> NativeUpdateFailureReason? {
        if app.pathComponents.contains("AppTranslocation") { return .quarantine }
        guard app.pathExtension == "app", requiredPath == nil || app.path == requiredPath else { return .location }
        let parent = app.deletingLastPathComponent()
        var appInfo = stat()
        var parentInfo = stat()
        guard lstat(app.path, &appInfo) == 0, lstat(parent.path, &parentInfo) == 0 else {
            return errno == EACCES || errno == EPERM ? .permission : .location
        }
        guard appInfo.st_mode & S_IFMT == S_IFDIR, parentInfo.st_mode & S_IFMT == S_IFDIR,
              requiredPath == nil || physicalFileURL(app.path)?.path == requiredPath else { return .location }
        // Match the publisher's ownership checks and the rights needed to make a
        // sibling staging directory and atomically exchange the installed bundle.
        let uid = getuid()
        guard appInfo.st_uid == uid, parentInfo.st_uid == 0 || parentInfo.st_uid == uid,
              !hasBlockingReplacementFlags(app: appInfo.st_flags, parent: parentInfo.st_flags),
              Darwin.access(app.path, W_OK | X_OK) == 0,
              Darwin.access(app.path, _DELETE_OK) == 0,
              Darwin.access(parent.path, W_OK | X_OK) == 0,
              Darwin.access(parent.path, _APPEND_OK | _RMFILE_OK) == 0 else { return .permission }
        return nil
    }

    static func hasBlockingReplacementFlags(app: UInt32, parent: UInt32) -> Bool {
        let blocking = UInt32(UF_IMMUTABLE | SF_IMMUTABLE | UF_APPEND | SF_APPEND | SF_RESTRICTED)
        // /Applications can carry SF_NOUNLINK. Only the app itself is exchanged.
        return (app | parent) & blocking != 0 || app & UInt32(SF_NOUNLINK) != 0
    }

    private static func verify(script: URL, workDir: URL, manifest: NativeUpdateManifest) async throws {
        let arguments = [script.path, "--verify", workDir.path, manifest.version,
            String(manifest.build), String(manifest.dmgSize), manifest.dmgSHA256]
        let environment = updaterEnvironment
        let result = await Task.detached(priority: .utility) {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/bin/bash")
            process.arguments = arguments
            process.environment = environment
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            do { try process.run(); process.waitUntilExit(); return process.terminationStatus }
            catch { return Int32(-1) }
        }.value
        guard result == 0 else { throw result == 75 ? UpdateError.mountedStage : UpdateError.verificationFailed }
    }

    private static func discard(_ workDir: URL) {
        guard FileManager.default.fileExists(atPath: workDir.path) else { return }
        try? FileManager.default.trashItem(at: workDir, resultingItemURL: nil)
    }

    static func physicalFileURL(_ path: String) -> URL? {
        // Foundation standardizes /private paths to aliases that the installer refuses.
        guard let physical = realpath(path, nil) else { return nil }
        defer { free(physical) }
        return URL(fileURLWithPath: String(cString: physical))
    }

    private struct Staged {
        let manifest: NativeUpdateManifest
        let workDir: URL
    }
    private enum UpdateError: Error, Equatable { case stagingUnavailable, verificationFailed, mountedStage }

    private static var updaterEnvironment: [String: String] {
        ["PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "HOME": NSHomeDirectory(), "TMPDIR": NSTemporaryDirectory()]
    }
}
