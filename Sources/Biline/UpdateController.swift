import AppKit
import BilineCore
import Darwin
import Foundation

/// Manages multi-source direct/GitHub update checks, CryptoKit Ed25519 + SHA-256
/// verification, bundle validation, and atomic Trash-backed self-replacement.
@MainActor
final class UpdateController: ObservableObject {
    static let shared = UpdateController()

    enum State: Equatable {
        case idle
        case checking
        case upToDate
        case available(UpdateRelease)
        case downloading(Double)
        case installing
        case installedInFinder(URL)
        case failed(String)
        case offlineDisabled
    }

    private enum Keys {
        static let autoCheck = "biline.update.autoCheck"
        static let includeBeta = "biline.update.includeBeta"
        static let customBaseURL = "biline.update.customBaseURL"
        static let lastCheckedAt = "biline.update.lastCheckedAt"
        static let skippedVersion = "biline.update.skippedVersion"
        static let cachedRelease = "biline.update.cachedRelease"
    }

    private nonisolated static let feedTimeout: TimeInterval = 8
    private static let zipTimeout: TimeInterval = 60
    private static let autoCheckInterval: TimeInterval = UpdateCheckPolicy.defaultAutoCheckInterval
    private nonisolated static let expectedBundleIdentifier = "com.dyifoo.biline"

    @Published var autoCheck: Bool {
        didSet {
            guard !isSyncingDefaults else { return }
            defaults.set(autoCheck, forKey: Keys.autoCheck)
        }
    }

    @Published var includeBeta: Bool {
        didSet {
            guard !isSyncingDefaults else { return }
            defaults.set(includeBeta, forKey: Keys.includeBeta)
            if !includeBeta, let cached = pendingRelease,
               let parsed = UpdateVersion(cached.version), parsed.isPrerelease {
                clearCachedRelease()
                pendingRelease = nil
                if case .available = state {
                    state = .idle
                }
            }
        }
    }

    @Published var customBaseURL: String {
        didSet {
            guard !isSyncingDefaults else { return }
            defaults.set(customBaseURL, forKey: Keys.customBaseURL)
        }
    }

    @Published var lastCheckedAt: Date? {
        didSet {
            guard !isSyncingDefaults else { return }
            if let lastCheckedAt {
                defaults.set(lastCheckedAt.timeIntervalSince1970, forKey: Keys.lastCheckedAt)
            } else {
                defaults.removeObject(forKey: Keys.lastCheckedAt)
            }
        }
    }

    @Published var skippedVersion: String {
        didSet {
            guard !isSyncingDefaults else { return }
            if skippedVersion.isEmpty {
                defaults.removeObject(forKey: Keys.skippedVersion)
            } else {
                defaults.set(skippedVersion, forKey: Keys.skippedVersion)
            }
        }
    }

    @Published private(set) var state: State = .idle
    @Published private(set) var pendingRelease: UpdateRelease?
    @Published var showUpdateSheet: Bool = false
    @Published var upToDateFeedbackNonce: Int = 0

    private let defaults: UserDefaults
    private let bundle: Bundle
    private var isSyncingDefaults = false
    private var launchCheckScheduled = false
    private var activeTask: Task<Void, Never>?
    private var activeTaskID = UUID()

    init(defaults: UserDefaults = .standard, bundle: Bundle = .main) {
        self.defaults = defaults
        self.bundle = bundle
        self.autoCheck = defaults.object(forKey: Keys.autoCheck) == nil
            ? true
            : defaults.bool(forKey: Keys.autoCheck)
        self.includeBeta = defaults.bool(forKey: Keys.includeBeta)
        self.customBaseURL = defaults.string(forKey: Keys.customBaseURL) ?? ""
        self.lastCheckedAt = Self.readDate(from: defaults, key: Keys.lastCheckedAt)
        self.skippedVersion = defaults.string(forKey: Keys.skippedVersion) ?? ""
        #if BILINE_OFFLINE_TESTS
        self.state = .offlineDisabled
        #else
        if !isOfflineBuild {
            restoreCachedReleaseOnLaunch()
        }
        #endif
    }

    deinit {
        activeTask?.cancel()
    }

    var currentVersion: String {
        (bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? "0.1.0"
    }

    var currentBuild: String {
        (bundle.object(forInfoDictionaryKey: "CFBundleVersion") as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? "1"
    }

    var unskippedAvailableRelease: UpdateRelease? {
        if case .available(let release) = state, !isSkipped(release) {
            return release
        }
        return nil
    }

    var isBusy: Bool {
        switch state {
        case .checking, .downloading, .installing:
            return true
        default:
            return false
        }
    }

    var verifiesSignatures: Bool { !effectivePublicKeyBase64.isEmpty }
    var hasDirectSource: Bool { effectiveConfiguredBaseURL != nil }

    var isOfflineBuild: Bool {
        #if BILINE_OFFLINE_TESTS
        return true
        #else
        return (bundle.object(forInfoDictionaryKey: "BilineOfflinePreview") as? Bool) == true
        #endif
    }

    func isSkipped(_ release: UpdateRelease) -> Bool {
        !skippedVersion.isEmpty && skippedVersion == release.version
    }

    /// Performs a quiet background check on launch (10-minute debounce) when
    /// `autoCheck` is enabled. Never pops an uninvited modal; only lights up the
    /// top-right update badge and Settings dot. Completely disabled in offline builds.
    func scheduleLaunchCheckIfNeeded() {
        #if BILINE_OFFLINE_TESTS
        return
        #else
        guard !isOfflineBuild else { return }
        guard !launchCheckScheduled else { return }
        launchCheckScheduled = true
        scheduleQuietCheckIfDue(delayMilliseconds: 1500)
        #endif
    }

    /// Re-checks quietly when the user returns to a long-running Biline session
    /// after at least `autoCheckInterval` (10 minutes) since the previous check.
    func scheduleForegroundCheckIfDue() {
        #if BILINE_OFFLINE_TESTS
        return
        #else
        guard !isOfflineBuild else { return }
        guard launchCheckScheduled, activeTask == nil else { return }
        scheduleQuietCheckIfDue(delayMilliseconds: 600)
        #endif
    }

    private func scheduleQuietCheckIfDue(delayMilliseconds: Int) {
        guard canRunQuietCheckNow, activeTask == nil else { return }
        guard UpdateCheckPolicy.shouldRunQuietCheck(
            autoCheck: autoCheck,
            lastCheckedAt: lastCheckedAt,
            interval: Self.autoCheckInterval
        ) else {
            return
        }
        let taskID = UUID()
        activeTaskID = taskID
        activeTask = Task { [weak self] in
            defer {
                if let self, self.activeTaskID == taskID {
                    self.activeTask = nil
                }
            }
            if delayMilliseconds > 0 {
                try? await Task.sleep(for: .milliseconds(delayMilliseconds))
            }
            guard !Task.isCancelled, let self else { return }
            guard self.canRunQuietCheckNow else { return }
            await self.performCheck(quiet: true)
        }
    }

    private var canRunQuietCheckNow: Bool {
        guard autoCheck else { return false }
        switch state {
        case .idle, .upToDate, .available, .failed:
            return true
        case .checking, .downloading, .installing, .installedInFinder, .offlineDisabled:
            return false
        }
    }

    private func restoreCachedReleaseOnLaunch() {
        let raw = defaults.data(forKey: Keys.cachedRelease)
        if let restored = UpdateCheckPolicy.restoreEligibleRelease(
            from: raw,
            currentVersion: currentVersion,
            includeBeta: includeBeta
        ) {
            pendingRelease = restored
            state = .available(restored)
        } else if raw != nil {
            clearCachedRelease()
        }
    }

    private func saveCachedRelease(_ release: UpdateRelease) {
        if let data = UpdateCheckPolicy.encodeCachedRelease(release) {
            defaults.set(data, forKey: Keys.cachedRelease)
        }
    }

    private func clearCachedRelease() {
        defaults.removeObject(forKey: Keys.cachedRelease)
    }

    func checkNow(presentSheetIfAvailable: Bool = false) {
        #if BILINE_OFFLINE_TESTS
        state = .offlineDisabled
        return
        #else
        guard !isOfflineBuild else {
            state = .offlineDisabled
            return
        }
        switch state {
        case .downloading, .installing:
            if presentSheetIfAvailable {
                showUpdateSheet = true
            }
            return
        default:
            break
        }
        activeTask?.cancel()
        let taskID = UUID()
        activeTaskID = taskID
        activeTask = Task { [weak self] in
            defer {
                if let self, self.activeTaskID == taskID {
                    self.activeTask = nil
                }
            }
            await self?.performCheck(quiet: false, presentSheetIfAvailable: presentSheetIfAvailable)
        }
        #endif
    }

    func openUpdateSheet() {
        guard pendingRelease != nil || unskippedAvailableRelease != nil || isBusy else { return }
        showUpdateSheet = true
    }

    func skipCurrentRelease() {
        if case .available(let release) = state {
            skippedVersion = release.version
        } else if let pendingRelease {
            skippedVersion = pendingRelease.version
        }
        showUpdateSheet = false
    }

    func cancelDownload() {
        guard case .downloading = state else { return }
        activeTask?.cancel()
        activeTask = nil
        if let pendingRelease {
            state = .available(pendingRelease)
        } else {
            state = .idle
        }
    }

    func downloadAndInstall(runInBackground: Bool = false) {
        #if BILINE_OFFLINE_TESTS
        state = .offlineDisabled
        return
        #else
        guard !isOfflineBuild else {
            state = .offlineDisabled
            return
        }
        switch state {
        case .downloading, .installing:
            if runInBackground { showUpdateSheet = false }
            return
        default:
            break
        }
        let targetRelease: UpdateRelease?
        if case .available(let release) = state {
            targetRelease = release
        } else {
            targetRelease = pendingRelease
        }
        guard let release = targetRelease else {
            checkNow(presentSheetIfAvailable: !runInBackground)
            return
        }
        pendingRelease = release
        if runInBackground {
            showUpdateSheet = false
        }
        activeTask?.cancel()
        let taskID = UUID()
        activeTaskID = taskID
        activeTask = Task { [weak self] in
            defer {
                if let self, self.activeTaskID == taskID {
                    self.activeTask = nil
                }
            }
            await self?.performDownloadAndInstall(release: release)
        }
        #endif
    }

    // MARK: - Internal Configuration

    private var effectiveConfiguredBaseURL: String? {
        if let plistValue = (bundle.object(forInfoDictionaryKey: "BilineUpdateBaseURL") as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines),
           !plistValue.isEmpty {
            return plistValue
        }
        if let envValue = ProcessInfo.processInfo.environment["BILINE_UPDATE_BASE_URL"]?
            .trimmingCharacters(in: .whitespacesAndNewlines),
           !envValue.isEmpty {
            return envValue
        }
        return nil
    }

    private var effectivePublicKeyBase64: String {
        if let plistKey = (bundle.object(forInfoDictionaryKey: "BilineUpdatePublicKey") as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines),
           !plistKey.isEmpty {
            return plistKey
        }
        if let envKey = ProcessInfo.processInfo.environment["BILINE_UPDATE_PUBLIC_KEY"]?
            .trimmingCharacters(in: .whitespacesAndNewlines),
           !envKey.isEmpty {
            return envKey
        }
        return ""
    }

    private static func readDate(from defaults: UserDefaults, key: String) -> Date? {
        if let date = defaults.object(forKey: key) as? Date {
            return date
        }
        if let timestamp = defaults.object(forKey: key) as? Double, timestamp > 0 {
            return Date(timeIntervalSince1970: timestamp)
        }
        return nil
    }

    // MARK: - Feed Check

    private func performCheck(quiet: Bool, presentSheetIfAvailable: Bool = false) async {
        let preflightResult = UpdateFeedChecker.preflight(
            customBaseURL: customBaseURL,
            configuredBaseURL: effectiveConfiguredBaseURL,
            publicKeyBase64: effectivePublicKeyBase64
        )
        let preflight: UpdateFeedChecker.Preflight
        switch preflightResult {
        case .success(let value):
            preflight = value
        case .failure(let error):
            if !quiet {
                state = .failed(error.message)
            }
            return
        }

        if !quiet {
            state = .checking
        }

        let version = currentVersion
        let userAgent = "Biline/\(version)"
        do {
            let outcome = try await UpdateFeedChecker.check(
                preflight: preflight,
                currentVersion: version,
                includeBeta: includeBeta,
                fetchFeed: { url in
                    try await Self.fetchJSONData(
                        from: url,
                        accept: "application/json",
                        userAgent: userAgent
                    )
                },
                fetchReleasesAPI: { url in
                    try await Self.fetchJSONData(
                        from: url,
                        accept: "application/vnd.github+json",
                        userAgent: userAgent
                    )
                }
            )
            guard !Task.isCancelled else { return }
            switch outcome {
            case .available(let candidate):
                lastCheckedAt = Date()
                pendingRelease = candidate
                saveCachedRelease(candidate)
                state = .available(candidate)
                if presentSheetIfAvailable {
                    showUpdateSheet = true
                }
            case .upToDate:
                lastCheckedAt = Date()
                pendingRelease = nil
                clearCachedRelease()
                state = quiet ? .idle : .upToDate
                if presentSheetIfAvailable {
                    upToDateFeedbackNonce += 1
                }
            case .failed(let message):
                if quiet {
                    if case .checking = state {
                        state = pendingRelease.map { .available($0) } ?? .idle
                    }
                } else {
                    state = .failed(message)
                }
            }
        } catch is CancellationError {
            return
        } catch {
            guard !Task.isCancelled else { return }
            if quiet {
                if case .checking = state {
                    state = pendingRelease.map { .available($0) } ?? .idle
                }
            } else {
                state = .failed(error.localizedDescription)
            }
        }
    }

    private nonisolated static func fetchJSONData(
        from url: URL,
        accept: String,
        userAgent: String
    ) async throws -> Data {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = feedTimeout
        config.timeoutIntervalForResource = feedTimeout + 1
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.urlCache = nil
        config.httpCookieStorage = nil

        let delegate = BilineSecureRedirectDelegate()
        let session = URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }

        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: feedTimeout)
        request.setValue(accept, forHTTPHeaderField: "Accept")
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        if url.host?.lowercased() == "api.github.com" {
            request.setValue("2022-11-28", forHTTPHeaderField: "X-GitHub-Api-Version")
        }

        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw UpdateTransportError.badResponse
        }
        guard (200..<300).contains(http.statusCode) else {
            throw UpdateTransportError.httpStatus(http.statusCode)
        }
        return data
    }

    // MARK: - Download, Verify, Extract & Install

    private func performDownloadAndInstall(release: UpdateRelease) async {
        let trimmedCustom = customBaseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        let validatedCustomBase: URL?
        do {
            validatedCustomBase = try UpdateSourceResolver.validateBaseURL(trimmedCustom)
        } catch {
            state = .failed(error.localizedDescription)
            return
        }

        let publicKey = effectivePublicKeyBase64
        if publicKey.isEmpty,
           let customBase = validatedCustomBase,
           !UpdateVerifier.isTrustedUnsignedSource(customBase) {
            state = .failed(
                UpdateVerificationError.untrustedMirrorForUnsignedBuild(customBase.absoluteString).localizedDescription
            )
            return
        }

        let candidates = UpdateSourceResolver.zipURLs(
            for: release,
            customBaseURL: trimmedCustom,
            configuredBaseURL: effectiveConfiguredBaseURL
        ).filter { url in
            !publicKey.isEmpty || UpdateVerifier.isTrustedUnsignedSource(url)
        }

        guard !candidates.isEmpty else {
            state = .failed("没有找到可用的安全更新包下载地址。")
            return
        }

        state = .downloading(0)
        var verifiedData: Data?
        var firstVerificationError: Error?
        var lastNetworkError: Error?

        for zipURL in candidates {
            if Task.isCancelled { return }
            let isCustomSource = UpdateSourceResolver.matchesCustomBase(zipURL, customBase: validatedCustomBase)
            do {
                let data = try await downloadArchiveData(from: zipURL, expectedSize: release.size) { [weak self] progress in
                    guard let self else { return }
                    if case .downloading(let current) = self.state, abs(progress - current) < 0.01 && progress < 1 {
                        return
                    }
                    self.state = .downloading(progress)
                }
                try UpdateVerifier.verify(
                    data: data,
                    release: release,
                    sourceURL: zipURL,
                    publicKeyBase64: publicKey
                )
                verifiedData = data
                break
            } catch is CancellationError {
                return
            } catch let verifyErr as UpdateVerificationError {
                if firstVerificationError == nil {
                    firstVerificationError = verifyErr
                }
                if isCustomSource {
                    break
                }
            } catch {
                lastNetworkError = error
            }
        }

        guard !Task.isCancelled else { return }
        guard let archiveData = verifiedData else {
            let surfaced = firstVerificationError ?? lastNetworkError
            state = .failed(surfaced?.localizedDescription ?? "下载更新包失败，请检查网络连接后重试。")
            return
        }

        state = .installing
        let expectedVersion = release.version
        do {
            let staged = try await Task.detached(priority: .userInitiated) {
                try Self.extractAndValidateBundle(archiveData: archiveData, expectedVersion: expectedVersion)
            }.value
            guard !Task.isCancelled else { return }
            try finishInstall(stagedAppURL: staged.appURL, stageDirectory: staged.stageDirectory, newVersion: release.version)
        } catch {
            state = .failed(error.localizedDescription)
        }
    }

    private func downloadArchiveData(
        from url: URL,
        expectedSize: Int,
        onProgress: @escaping @MainActor (Double) -> Void
    ) async throws -> Data {
        let downloader = BilineArchiveDownloadSession(
            timeout: Self.zipTimeout,
            expectedSize: expectedSize,
            userAgent: "Biline/\(currentVersion)",
            onProgress: onProgress
        )
        return try await downloader.download(from: url)
    }

    private nonisolated static func extractAndValidateBundle(
        archiveData: Data,
        expectedVersion: String
    ) throws -> (appURL: URL, stageDirectory: URL) {
        let fm = FileManager.default
        let stageDir = fm.temporaryDirectory.appendingPathComponent("biline-update-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: stageDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])

        let zipURL = stageDir.appendingPathComponent("Biline-update.zip")
        try archiveData.write(to: zipURL, options: .atomic)

        let extractDir = stageDir.appendingPathComponent("extracted", isDirectory: true)
        try fm.createDirectory(at: extractDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o755])

        let ditto = try runProcess(
            executable: "/usr/bin/ditto",
            arguments: ["-x", "-k", zipURL.path, extractDir.path]
        )
        guard ditto.status == 0 else {
            throw BilineUpdateInstallError.extractionFailed(ditto.output)
        }

        let appURL = extractDir.appendingPathComponent("Biline.app", isDirectory: true)
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: appURL.path, isDirectory: &isDir), isDir.boolValue else {
            throw BilineUpdateInstallError.missingBundle
        }
        let values = try appURL.resourceValues(forKeys: [.isSymbolicLinkKey])
        if values.isSymbolicLink == true {
            throw BilineUpdateInstallError.invalidBundle("更新包中的 Biline.app 不能是符号链接。")
        }

        stripQuarantineIfPresent(at: appURL)

        let infoPlistURL = appURL.appendingPathComponent("Contents/Info.plist")
        guard let info = NSDictionary(contentsOf: infoPlistURL) as? [String: Any] else {
            throw BilineUpdateInstallError.invalidBundle("无法读取更新包中的 Info.plist。")
        }

        let bundleID = (info["CFBundleIdentifier"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard bundleID == expectedBundleIdentifier else {
            throw BilineUpdateInstallError.bundleIdentifierMismatch(bundleID)
        }

        let rawShortVersion = (info["CFBundleShortVersionString"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let normalizedActual = UpdateVersion(rawShortVersion)?.description ?? rawShortVersion
        let normalizedExpected = UpdateVersion(expectedVersion)?.description ?? expectedVersion
        guard rawShortVersion == expectedVersion || normalizedActual == normalizedExpected else {
            throw BilineUpdateInstallError.bundleVersionMismatch(expected: expectedVersion, actual: rawShortVersion)
        }

        let codesign = try runProcess(
            executable: "/usr/bin/codesign",
            arguments: ["--verify", "--deep", "--strict", appURL.path]
        )
        guard codesign.status == 0 else {
            throw BilineUpdateInstallError.codesignFailed(codesign.output)
        }

        return (appURL: appURL, stageDirectory: stageDir)
    }

    private nonisolated static func stripQuarantineIfPresent(at rootURL: URL) {
        _ = removexattr(rootURL.path, "com.apple.quarantine", XATTR_NOFOLLOW)
        guard let enumerator = FileManager.default.enumerator(
            at: rootURL,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        ) else {
            return
        }
        for case let fileURL as URL in enumerator {
            _ = removexattr(fileURL.path, "com.apple.quarantine", XATTR_NOFOLLOW)
        }
    }

    private nonisolated static func runProcess(
        executable: String,
        arguments: [String]
    ) throws -> (status: Int32, output: String) {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: executable)
        task.arguments = arguments
        let pipe = Pipe()
        task.standardOutput = pipe
        task.standardError = pipe
        try task.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        task.waitUntilExit()
        let output = String(data: data, encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return (task.terminationStatus, output)
    }

    private func finishInstall(stagedAppURL: URL, stageDirectory: URL, newVersion: String) throws {
        if WorkspaceExitGuard.shared.hasUnresolvedDraft {
            NSWorkspace.shared.activateFileViewerSelecting([stagedAppURL])
            state = .installedInFinder(stagedAppURL)
            return
        }

        let currentAppURL = bundle.bundleURL.standardizedFileURL
        let parentURL = currentAppURL.deletingLastPathComponent()
        let fm = FileManager.default

        let canReplaceInPlace = currentAppURL.pathExtension.lowercased() == "app"
            && !currentAppURL.path.hasPrefix("/Volumes/")
            && fm.isWritableFile(atPath: parentURL.path)

        guard canReplaceInPlace else {
            NSWorkspace.shared.activateFileViewerSelecting([stagedAppURL])
            state = .installedInFinder(stagedAppURL)
            return
        }

        let oldVersionSanitized = currentVersion
            .replacingOccurrences(of: "/", with: "-")
            .replacingOccurrences(of: ":", with: "-")
        let timestamp = Self.losAngelesTimestamp()
        let trashDir = URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent(".Trash", isDirectory: true)
        var trashAppURL = trashDir.appendingPathComponent("Biline-\(oldVersionSanitized)-\(timestamp).app")
        if fm.fileExists(atPath: trashAppURL.path) {
            trashAppURL = trashDir.appendingPathComponent(
                "Biline-\(oldVersionSanitized)-\(timestamp)-\(Int.random(in: 100...999)).app"
            )
        }

        let script = """
        PID="$1"
        TARGET_APP="$2"
        NEW_APP="$3"
        TRASH_APP="$4"
        i=0
        while kill -0 "$PID" 2>/dev/null; do
          i=$((i + 1))
          if [ "$i" -gt 150 ]; then break; fi
          sleep 0.1
        done
        mkdir -p "$(dirname "$TRASH_APP")"
        if [ -e "$TARGET_APP" ]; then
          mv "$TARGET_APP" "$TRASH_APP" || { /usr/bin/open -R "$NEW_APP" 2>/dev/null || true; exit 1; }
        fi
        if mv "$NEW_APP" "$TARGET_APP"; then
          touch "$TARGET_APP" 2>/dev/null || true
          /usr/bin/open "$TARGET_APP"
        else
          if [ -e "$TRASH_APP" ] && [ ! -e "$TARGET_APP" ]; then
            mv "$TRASH_APP" "$TARGET_APP" 2>/dev/null || true
          fi
          /usr/bin/open -R "$NEW_APP" 2>/dev/null || true
          exit 1
        fi
        """

        let pidString = String(ProcessInfo.processInfo.processIdentifier)
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/bin/sh")
        task.arguments = [
            "-c",
            script,
            "biline-updater",
            pidString,
            currentAppURL.path,
            stagedAppURL.path,
            trashAppURL.path,
        ]
        task.standardInput = FileHandle.nullDevice
        task.standardOutput = FileHandle.nullDevice
        task.standardError = FileHandle.nullDevice
        try task.run()
        if skippedVersion == newVersion {
            skippedVersion = ""
        }
        clearCachedRelease()
        NSApp.terminate(nil)
    }

    private static func losAngelesTimestamp() -> String {
        let formatter = DateFormatter()
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "America/Los_Angeles") ?? .current
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        return formatter.string(from: Date())
    }
}

private enum BilineUpdateInstallError: LocalizedError {
    case extractionFailed(String)
    case missingBundle
    case invalidBundle(String)
    case bundleIdentifierMismatch(String)
    case bundleVersionMismatch(expected: String, actual: String)
    case codesignFailed(String)

    var errorDescription: String? {
        switch self {
        case .extractionFailed(let detail):
            return detail.isEmpty ? "解压更新包失败。" : "解压更新包失败：\(detail)"
        case .missingBundle:
            return "更新包中未找到 Biline.app。"
        case .invalidBundle(let reason):
            return reason
        case .bundleIdentifierMismatch(let actual):
            return "更新包的 Bundle ID 不匹配（\(actual)），已拒绝安装。"
        case .bundleVersionMismatch(let expected, let actual):
            return "更新包内的版本号（\(actual)）与清单版本（\(expected)）不一致，已拒绝安装。"
        case .codesignFailed:
            return "更新包的 macOS 代码签名校验未通过，已拒绝安装。"
        }
    }
}

private final class BilineSecureRedirectDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        guard let target = request.url,
              (try? UpdateSourceResolver.validateDownloadURL(target.absoluteString)) != nil
        else {
            task.cancel()
            completionHandler(nil)
            return
        }
        completionHandler(request)
    }
}

private final class BilineArchiveDownloadSession: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    private let timeout: TimeInterval
    private let expectedSize: Int
    private let userAgent: String
    private let onProgress: @MainActor (Double) -> Void

    private let lock = NSLock()
    private var continuation: CheckedContinuation<Data, Error>?
    private var downloadTask: URLSessionDownloadTask?
    private var session: URLSession?

    init(
        timeout: TimeInterval,
        expectedSize: Int,
        userAgent: String,
        onProgress: @escaping @MainActor (Double) -> Void
    ) {
        self.timeout = timeout
        self.expectedSize = expectedSize
        self.userAgent = userAgent
        self.onProgress = onProgress
    }

    func download(from url: URL) async throws -> Data {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Data, Error>) in
                let config = URLSessionConfiguration.ephemeral
                config.timeoutIntervalForRequest = min(20, timeout)
                config.timeoutIntervalForResource = timeout
                config.requestCachePolicy = .reloadIgnoringLocalCacheData
                config.urlCache = nil
                config.httpCookieStorage = nil

                let urlSession = URLSession(configuration: config, delegate: self, delegateQueue: nil)
                var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: timeout)
                request.setValue(userAgent, forHTTPHeaderField: "User-Agent")

                let task = urlSession.downloadTask(with: request)
                lock.lock()
                self.continuation = cont
                self.session = urlSession
                self.downloadTask = task
                lock.unlock()
                task.resume()
            }
        } onCancel: {
            self.cancel()
        }
    }

    private func cancel() {
        lock.lock()
        let task = downloadTask
        let sess = session
        let cont = continuation
        continuation = nil
        downloadTask = nil
        session = nil
        lock.unlock()

        task?.cancel()
        sess?.invalidateAndCancel()
        cont?.resume(throwing: CancellationError())
    }

    private func finish(_ result: Result<Data, Error>) {
        lock.lock()
        let cont = continuation
        let sess = session
        continuation = nil
        downloadTask = nil
        session = nil
        lock.unlock()

        sess?.finishTasksAndInvalidate()
        switch result {
        case .success(let data):
            cont?.resume(returning: data)
        case .failure(let error):
            cont?.resume(throwing: error)
        }
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        guard let target = request.url,
              (try? UpdateSourceResolver.validateDownloadURL(target.absoluteString)) != nil
        else {
            finish(.failure(UpdateTransportError.insecureRedirect))
            completionHandler(nil)
            return
        }
        completionHandler(request)
    }

    func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didWriteData bytesWritten: Int64,
        totalBytesWritten: Int64,
        totalBytesExpectedToWrite: Int64
    ) {
        let denominator: Double
        if totalBytesExpectedToWrite > 0 {
            denominator = Double(totalBytesExpectedToWrite)
        } else if expectedSize > 0 {
            denominator = Double(expectedSize)
        } else {
            return
        }
        let fraction = min(1, max(0, Double(totalBytesWritten) / denominator))
        let callback = onProgress
        Task { @MainActor in
            callback(fraction)
        }
    }

    func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didFinishDownloadingTo location: URL
    ) {
        if let http = downloadTask.response as? HTTPURLResponse,
           !(200..<300).contains(http.statusCode) {
            finish(.failure(UpdateTransportError.httpStatus(http.statusCode)))
            return
        }
        do {
            let data = try Data(contentsOf: location)
            let callback = onProgress
            Task { @MainActor in
                callback(1.0)
            }
            finish(.success(data))
        } catch {
            finish(.failure(error))
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if let error {
            if (error as NSError).code == NSURLErrorCancelled {
                finish(.failure(CancellationError()))
            } else {
                finish(.failure(error))
            }
        }
    }
}
