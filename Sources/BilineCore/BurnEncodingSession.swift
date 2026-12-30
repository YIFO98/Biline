import Foundation
import Darwin

/// Only frame encoding runs in this process. The host retains the destination,
/// overwrite consent, receipt, original-file move, and database connection.
struct FrameEncodingRequest: Codable, Sendable {
    let source: URL
    let inspection: MediaInspection
    let cues: [SubtitleCue]
    let style: SubtitleStylePreset
    let mode: SubtitleExportMode
    let codec: BurnCodec
    let options: BurnCustomOptions
    let needsSubtitles: Bool
    let stage: EncodingStage
}

struct EncodedFrames: Codable, Sendable {
    let frames: Int
    let stamp: MediaStamp
    let width: Int
    let height: Int
    let fps: Double
    let hasAudio: Bool
    let audioStrategy: String
}

/// AVAssetWriter also creates .sb-* files at the movie's location. Put the entire
/// encoding in an exclusively created directory so cancellation can retire them
/// after process exit without globbing the user's output directory.
struct EncodingStage: Codable, Sendable {
    let id: UUID
    let folder: URL
    private let device: UInt64
    private let inode: UInt64

    init(parent: URL) throws {
        let id = UUID()
        let directory = parent.appendingPathComponent(".biline-encode-\(id.uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        let identity = try Self.identity(directory)
        self.id = id
        folder = directory
        device = identity.device
        inode = identity.inode
    }

    private static func identity(_ url: URL) throws -> (device: UInt64, inode: UInt64) {
        let a = try FileManager.default.attributesOfItem(atPath: url.path)
        guard a[.type] as? FileAttributeType == .typeDirectory,
              let dev = a[.systemNumber] as? NSNumber,
              let ino = a[.systemFileNumber] as? NSNumber else { throw CocoaError(.fileReadUnknown) }
        return (dev.uint64Value, ino.uint64Value)
    }

    func verify() throws {
        guard folder.isFileURL, folder.lastPathComponent == ".biline-encode-\(id.uuidString)",
              try Self.identity(folder) == (device, inode) else {
            throw ExportDestination.ExportError.destinationChanged
        }
    }

    func file(_ codec: BurnCodec) -> URL {
        folder.appendingPathComponent("render.\(codec.fileExtension)")
    }

    func retire() throws {
        try verify()
        try FileManager.default.trashItem(at: folder, resultingItemURL: nil)
    }
}

private enum EncodingMessage: Codable {
    case progress(BurnProgressMetrics)
    case sealed(EncodedFrames)
    case sourceChanged
    case failed(String)
}

private enum EncodingWorkerError: LocalizedError {
    case unavailable, interrupted, invalidInput
    case failed(String)
    var errorDescription: String? {
        switch self {
        case .unavailable: return "无法启动本次本地编码，请检查应用和输出位置。"
        case .interrupted: return "本地编码意外中断，没有发布成品。"
        case .invalidInput: return "编码任务的文件或输入已变化，请重新确认。"
        case .failed(let message): return message
        }
    }
}

private struct EncodingEnvelope: Codable {
    let parent: pid_t
    let request: FrameEncodingRequest
}

/// Binary plists preserve media timestamps. Length prefixes let the parent
/// consume progress as it arrives, without polling a file or parsing log lines.
private enum EncodingPipe {
    static func send<T: Encodable>(_ value: T, to file: FileHandle) throws {
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        let data = try encoder.encode(value)
        guard let count = UInt32(exactly: data.count) else { throw EncodingWorkerError.invalidInput }
        let head = withUnsafeBytes(of: count.bigEndian) { Data($0) }
        try file.write(contentsOf: head + data)
    }

    static func read<T: Decodable>(_ type: T.Type, from file: FileHandle) throws -> T {
        func bytes(_ size: Int) throws -> Data {
            var data = Data()
            while data.count < size {
                guard let part = try file.read(upToCount: min(65536, size - data.count)), !part.isEmpty else {
                    throw EncodingWorkerError.interrupted
                }
                data.append(part)
            }
            return data
        }
        let length = try bytes(4).reduce(0) { ($0 << 8) | Int($1) }
        guard length > 0 else { throw EncodingWorkerError.invalidInput }
        return try PropertyListDecoder().decode(type, from: bytes(length))
    }
}

/// A session owns exactly one child. Lifecycle state is locked, while process I/O
/// and waits run on a private queue. No AVFoundation call is made on cancel.
public final class BurnEncodingSession: @unchecked Sendable {
    public static let workerFlag = "--biline-local-frame-encoder"
    private final class ImageAnchor: NSObject {}

    private let lock = NSLock()
    private var child: Process?
    private var cancelled = false
    private var started = false
    private var lastFrameAt = DispatchTime.now()
    private var sentWaitNotice = false
    private var lastFrames = 0
    public init() {}

    public static let waitNotice = "编码暂未推进，硬件编码器可能正被占用。可点暂停，稍后重试。"

    /// A framework or command-line library consumer may have no application
    /// executable. App and batch callers explicitly require the isolated session.
    static var workerURL: URL? {
        let bundle = Bundle(for: ImageAnchor.self)
        let candidate: URL?
        if bundle.bundleURL.pathExtension == "xctest" {
            // SwiftPM places its executable next to the test products.
            candidate = bundle.bundleURL.deletingLastPathComponent().appendingPathComponent("Biline")
        } else {
            candidate = Bundle.main.executableURL
        }
        guard let url = candidate, url.lastPathComponent == "Biline",
              FileManager.default.isExecutableFile(atPath: url.path),
              (try? url.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) != true else { return nil }
        return url
    }

    var processID: pid_t? { lock.withLock { child?.processIdentifier } }
    public var isCancelled: Bool { lock.withLock { cancelled } }

    public func cancel() {
        let active = lock.withLock { () -> Process? in
            guard !cancelled else { return nil }
            cancelled = true
            return child
        }
        // A process-scoped termination request can interrupt even a synchronous
        // VideoToolbox XPC wait. The parent still waits for exit before cleanup.
        if let active, active.isRunning { active.terminate() }
    }

    private func recordProgress(_ count: Int) -> Bool {
        lock.withLock {
            guard !cancelled, child != nil, count > lastFrames else { return false }
            lastFrames = count
            lastFrameAt = .now()
            sentWaitNotice = false
            return true
        }
    }

    private func needsNotice() -> Bool {
        lock.withLock {
            guard child != nil, !cancelled, !sentWaitNotice,
                  DispatchTime.now() >= lastFrameAt + .seconds(4) else { return false }
            sentWaitNotice = true
            return true
        }
    }

    func render(
        _ request: FrameEncodingRequest,
        onProgress: (@Sendable (Double) -> Void)?,
        onMetrics: (@Sendable (BurnProgressMetrics) -> Void)?,
        onWaiting: (@Sendable () -> Void)?
    ) async throws -> EncodedFrames {
        guard let binary = Self.workerURL else { throw EncodingWorkerError.unavailable }
        try Task.checkCancellation()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                DispatchQueue(label: "com.dyifoo.biline.encoder.pipe", qos: .userInitiated).async { [self] in
                    do {
                        let result = try exchange(binary: binary, request: request, onProgress: onProgress,
                                                  onMetrics: onMetrics, onWaiting: onWaiting)
                        continuation.resume(returning: result)
                    } catch {
                        continuation.resume(throwing: isCancelled ? CancellationError() : error)
                    }
                }
            }
        } onCancel: {
            self.cancel()
        }
    }

    private func exchange(
        binary: URL, request: FrameEncodingRequest,
        onProgress: (@Sendable (Double) -> Void)?,
        onMetrics: (@Sendable (BurnProgressMetrics) -> Void)?,
        onWaiting: (@Sendable () -> Void)?
    ) throws -> EncodedFrames {
        try lock.withLock {
            guard !started else { throw EncodingWorkerError.invalidInput }
            guard !cancelled else { throw CancellationError() }
            started = true
        }
        let worker = Process()
        let input = Pipe()
        let output = Pipe()
        worker.executableURL = binary
        worker.arguments = [Self.workerFlag]
        worker.environment = ["TZ": "America/Los_Angeles"]
        worker.standardInput = input
        worker.standardOutput = output
        worker.standardError = FileHandle.nullDevice
        worker.qualityOfService = .userInitiated
        // A user may cancel while the host is sending a large transcript.
        guard fcntl(input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1) != -1 else {
            throw EncodingWorkerError.unavailable
        }
        try worker.run()
        let stop = lock.withLock {
            child = worker
            lastFrameAt = .now()
            return cancelled
        }
        let monitor = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .utility))
        monitor.schedule(deadline: .now() + .seconds(4), repeating: .seconds(1))
        monitor.setEventHandler { [weak self] in
            if self?.needsNotice() == true { onWaiting?() }
        }
        monitor.resume()
        defer {
            monitor.cancel()
            try? input.fileHandleForWriting.close()
            try? output.fileHandleForReading.close()
            if worker.isRunning { worker.terminate() }
            worker.waitUntilExit()
            lock.withLock { child = nil }
        }
        guard !stop else { throw CancellationError() }
        try EncodingPipe.send(EncodingEnvelope(parent: getpid(), request: request), to: input.fileHandleForWriting)
        try input.fileHandleForWriting.close()
        while true {
            let message = try EncodingPipe.read(EncodingMessage.self, from: output.fileHandleForReading)
            guard !isCancelled else { throw CancellationError() }
            switch message {
            case .progress(let metrics):
                if recordProgress(metrics.renderedFrames) {
                    onProgress?(metrics.progress)
                    onMetrics?(metrics)
                }
            case .sealed(let result):
                worker.waitUntilExit()
                guard !isCancelled else { throw CancellationError() }
                guard worker.terminationReason == .exit, worker.terminationStatus == 0 else {
                    throw EncodingWorkerError.interrupted
                }
                return result
            case .failed(let message): throw EncodingWorkerError.failed(message)
            case .sourceChanged: throw MediaPreflightError.sourceChanged
            }
        }
    }

    /// Entered before SwiftUI starts. No app state, database, installer, model
    /// provider, or update controller is initialized in the encoding worker.
    public static func runWorker() -> Never {
        let parent = getppid()
        guard parent > 1, CommandLine.arguments == [CommandLine.arguments[0], workerFlag] else { _exit(64) }
        for descriptor in [STDIN_FILENO, STDOUT_FILENO] {
            var info = stat()
            guard fstat(descriptor, &info) == 0, (info.st_mode & S_IFMT) == S_IFIFO else { _exit(64) }
        }
        signal(SIGTERM, SIG_DFL)
        var set = sigset_t()
        sigemptyset(&set)
        sigaddset(&set, SIGTERM)
        pthread_sigmask(SIG_UNBLOCK, &set, nil)
        let watch = DispatchSource.makeProcessSource(identifier: parent, eventMask: .exit,
                                                     queue: DispatchQueue.global(qos: .utility))
        watch.setEventHandler { _exit(1) }
        watch.resume()
        Task.detached(priority: .userInitiated) {
            defer { watch.cancel() }
            do {
                let envelope = try EncodingPipe.read(EncodingEnvelope.self, from: .standardInput)
                let job = envelope.request
                guard envelope.parent == parent, getppid() == parent, job.source.isFileURL,
                      job.inspection.isCurrent(job.source) else { throw MediaPreflightError.sourceChanged }
                try job.stage.verify()
                guard try FileManager.default.contentsOfDirectory(atPath: job.stage.folder.path).isEmpty else {
                    throw EncodingWorkerError.invalidInput
                }
                let encoded = try await SubtitleBurner.encodeFrames(job) { metrics in
                    do { try EncodingPipe.send(EncodingMessage.progress(metrics), to: .standardOutput) }
                    catch { _exit(1) }
                }
                try job.stage.verify()
                try EncodingPipe.send(EncodingMessage.sealed(encoded), to: .standardOutput)
            } catch MediaPreflightError.sourceChanged {
                try? EncodingPipe.send(EncodingMessage.sourceChanged, to: .standardOutput)
                _exit(1)
            } catch {
                try? EncodingPipe.send(EncodingMessage.failed(error.localizedDescription), to: .standardOutput)
                _exit(1)
            }
            _exit(0)
        }
        dispatchMain()
    }
}
