import Foundation

// MARK: - Local Whisper Model Catalog & One-Click Safe Downloader

public struct WhisperModelOption: Identifiable, Hashable, Sendable {
    public let id: String
    public let fileName: String
    public let displayName: String
    public let badge: String?
    public let sizeLabel: String
    public let expectedMinBytes: Int64
    public let downloadURL: URL
    public let summary: String

    public init(
        id: String,
        fileName: String,
        displayName: String,
        badge: String?,
        sizeLabel: String,
        expectedMinBytes: Int64,
        downloadURL: URL,
        summary: String
    ) {
        self.id = id
        self.fileName = fileName
        self.displayName = displayName
        self.badge = badge
        self.sizeLabel = sizeLabel
        self.expectedMinBytes = expectedMinBytes
        self.downloadURL = downloadURL
        self.summary = summary
    }

    public static let catalog: [WhisperModelOption] = [
        WhisperModelOption(
            id: "large-v3-turbo-q8_0",
            fileName: "ggml-large-v3-turbo-q8_0.bin",
            displayName: "Large v3 Turbo（Q8 量化版）",
            badge: "推荐",
            sizeLabel: "约 874 MB",
            expectedMinBytes: 750_000_000,
            downloadURL: URL(string: "https://huggingface.co/ggerganov/whisper.cpp/resolve/main/ggml-large-v3-turbo-q8_0.bin")!,
            summary: "中文准度接近全精度、体积减半，Apple Silicon 跑 3 分钟约 5 秒。"
        ),
        WhisperModelOption(
            id: "large-v3-turbo",
            fileName: "ggml-large-v3-turbo.bin",
            displayName: "Large v3 Turbo（标准全精度）",
            badge: "高准度",
            sizeLabel: "约 1.62 GB",
            expectedMinBytes: 1_450_000_000,
            downloadURL: URL(string: "https://huggingface.co/ggerganov/whisper.cpp/resolve/main/ggml-large-v3-turbo.bin")!,
            summary: "全精度多语种主力模型，中英混读与口语断句最稳。"
        ),
        WhisperModelOption(
            id: "medium",
            fileName: "ggml-medium.bin",
            displayName: "Medium（经典均衡版）",
            badge: nil,
            sizeLabel: "约 1.53 GB",
            expectedMinBytes: 1_350_000_000,
            downloadURL: URL(string: "https://huggingface.co/ggerganov/whisper.cpp/resolve/main/ggml-medium.bin")!,
            summary: "老牌稳定模型，中文口播表现扎实。"
        ),
        WhisperModelOption(
            id: "base",
            fileName: "ggml-base.bin",
            displayName: "Base（极速轻量试跑）",
            badge: "轻量",
            sizeLabel: "约 148 MB",
            expectedMinBytes: 120_000_000,
            downloadURL: URL(string: "https://huggingface.co/ggerganov/whisper.cpp/resolve/main/ggml-base.bin")!,
            summary: "下载最快，适合先测试本机离线链路；正式中文片建议上 Turbo。"
        ),
    ]
}

public enum WhisperModelError: LocalizedError, Sendable {
    case offlineBuildBlocked
    case invalidResponse(Int)
    case incompleteFile(actualBytes: Int64, expectedMinBytes: Int64)
    case cancelled

    public var errorDescription: String? {
        switch self {
        case .offlineBuildBlocked:
            return "当前为离线验收模式，已禁止下载外部模型文件。"
        case .invalidResponse(let code):
            return "模型下载源返回异常状态（HTTP \(code)），请稍后重试或检查网络代理。"
        case .incompleteFile(let actual, let expected):
            let mb = Double(actual) / 1_048_576.0
            let expMb = Double(expected) / 1_048_576.0
            return String(format: "模型文件不完整（仅 %.1f MB，预期至少 %.0f MB），已自动清理半成品。", mb, expMb)
        case .cancelled:
            return "已取消模型下载。"
        }
    }
}

public enum WhisperModelManager {

    /// Canonical directory where Biline stores managed Whisper models (`discoverWhisperModels` searches here first).
    public static func defaultModelsDirectory() -> URL {
        #if BILINE_OFFLINE_TESTS
        return FileManager.default.temporaryDirectory.appendingPathComponent("BilineOfflineModels", isDirectory: true)
        #else
        let appSup = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        return appSup.appendingPathComponent("Biline/models", isDirectory: true)
        #endif
    }

    public static func installedURL(for option: WhisperModelOption, in directory: URL? = nil, discovered: [URL] = []) -> URL? {
        let dir = directory ?? defaultModelsDirectory()
        let direct = dir.appendingPathComponent(option.fileName)
        if FileManager.default.fileExists(atPath: direct.path) {
            return direct
        }
        return discovered.first { $0.lastPathComponent.caseInsensitiveCompare(option.fileName) == .orderedSame }
    }

    /// Safely moves a downloaded Whisper model into macOS Trash (never `rm`).
    @discardableResult
    public static func trashInstalledModel(at url: URL) throws -> Bool {
        guard FileManager.default.fileExists(atPath: url.path) else { return false }
        try FileManager.default.trashItem(at: url, resultingItemURL: nil)
        return true
    }

    /// Downloads a Whisper ggml model with live progress, atomic `.part -> .bin` promotion, and size validation.
    public static func downloadModel(
        _ option: WhisperModelOption,
        toDirectory directory: URL? = nil,
        onProgress: @escaping @Sendable (Double, Int64, Int64) -> Void
    ) async throws -> URL {
        #if BILINE_OFFLINE_TESTS
        throw WhisperModelError.offlineBuildBlocked
        #else
        let targetDir = directory ?? defaultModelsDirectory()
        try FileManager.default.createDirectory(at: targetDir, withIntermediateDirectories: true)
        let destURL = targetDir.appendingPathComponent(option.fileName)
        let partURL = targetDir.appendingPathComponent(option.fileName + ".part")

        if FileManager.default.fileExists(atPath: partURL.path) {
            try? FileManager.default.trashItem(at: partURL, resultingItemURL: nil)
        }

        let delegate = ModelDownloadDelegate(
            partURL: partURL,
            expectedMinBytes: option.expectedMinBytes,
            onProgress: onProgress
        )
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 60
        config.timeoutIntervalForResource = 3600
        let session = URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
        defer { session.invalidateAndCancel() }

        let task = session.downloadTask(with: option.downloadURL)

        let downloadedPart: URL = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { cont in
                delegate.install(continuation: cont)
                task.resume()
            }
        } onCancel: {
            task.cancel()
        }

        let attrs = try FileManager.default.attributesOfItem(atPath: downloadedPart.path)
        let actualSize = (attrs[.size] as? NSNumber)?.int64Value ?? 0
        guard actualSize >= option.expectedMinBytes else {
            try? FileManager.default.trashItem(at: downloadedPart, resultingItemURL: nil)
            throw WhisperModelError.incompleteFile(actualBytes: actualSize, expectedMinBytes: option.expectedMinBytes)
        }

        if FileManager.default.fileExists(atPath: destURL.path) {
            try? FileManager.default.trashItem(at: destURL, resultingItemURL: nil)
        }
        try FileManager.default.moveItem(at: downloadedPart, to: destURL)
        return destURL
        #endif
    }
}

private final class ModelDownloadDelegate: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    private let partURL: URL
    private let expectedMinBytes: Int64
    private let onProgress: @Sendable (Double, Int64, Int64) -> Void
    private let lock = NSLock()
    private var continuation: CheckedContinuation<URL, Error>?
    private var finished = false

    init(
        partURL: URL,
        expectedMinBytes: Int64,
        onProgress: @escaping @Sendable (Double, Int64, Int64) -> Void
    ) {
        self.partURL = partURL
        self.expectedMinBytes = expectedMinBytes
        self.onProgress = onProgress
    }

    func install(continuation: CheckedContinuation<URL, Error>) {
        lock.lock()
        self.continuation = continuation
        lock.unlock()
    }

    private func finish(_ result: Result<URL, Error>) {
        lock.lock()
        guard !finished else {
            lock.unlock()
            return
        }
        finished = true
        let cont = continuation
        continuation = nil
        lock.unlock()
        cont?.resume(with: result)
    }

    func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didWriteData bytesWritten: Int64,
        totalBytesWritten: Int64,
        totalBytesExpectedToWrite: Int64
    ) {
        let denom = totalBytesExpectedToWrite > 0 ? totalBytesExpectedToWrite : expectedMinBytes
        let pct = denom > 0 ? min(0.99, max(0, Double(totalBytesWritten) / Double(denom))) : 0
        onProgress(pct, totalBytesWritten, denom)
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        if let http = downloadTask.response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            finish(.failure(WhisperModelError.invalidResponse(http.statusCode)))
            return
        }
        do {
            if FileManager.default.fileExists(atPath: partURL.path) {
                try? FileManager.default.trashItem(at: partURL, resultingItemURL: nil)
            }
            try FileManager.default.moveItem(at: location, to: partURL)
            onProgress(1.0, expectedMinBytes, expectedMinBytes)
            finish(.success(partURL))
        } catch {
            finish(.failure(error))
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let error else { return }
        let ns = error as NSError
        if ns.domain == NSURLErrorDomain && ns.code == NSURLErrorCancelled {
            finish(.failure(WhisperModelError.cancelled))
        } else {
            finish(.failure(error))
        }
    }
}
