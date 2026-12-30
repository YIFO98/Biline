import Foundation
import AVFoundation

// MARK: - Smart Skip Planner, Media Probe, Waveform Extractor & YouTube Service

public enum SmartSkipPlanner {
    /// Builds a transparent 5-stage adaptive plan where existing subtitles automatically skip unnecessary ASR / translation.
    public static func makePlan(for probe: MediaProbeResult) -> PipelinePlan {
        var plan = PipelinePlan()
        plan[.importMedia] = .pending

        if probe.detectedSubtitleIsBilingual && probe.externalSubtitlePath != nil {
            plan[.transcribe] = .skipped(reason: "已导入完整双语字幕，跳过语音转写")
            plan[.alignSegment] = .skipped(reason: "保留原双语时间轴（可随时手动校准）")
            plan[.translate] = .skipped(reason: "已有中英双轨，跳过云端翻译（$0.00）")
            plan[.exportBurn] = .pending
            return plan
        }

        if probe.externalSubtitlePath != nil {
            plan[.transcribe] = .skipped(reason: "已载入外挂原文，跳过语音转写")
            plan[.alignSegment] = .pending
            plan[.translate] = .pending
            plan[.exportBurn] = .pending
            return plan
        }

        if probe.hasEmbeddedSubtitles {
            plan[.transcribe] = .skipped(reason: "已提取视频内嵌软字幕，跳过转写")
            plan[.alignSegment] = .pending
            plan[.translate] = .pending
            plan[.exportBurn] = .pending
            return plan
        }

        if probe.sourceKind == "youtube" && !probe.youtubeManualSubs.isEmpty {
            let langs = probe.youtubeManualSubs.prefix(3).joined(separator: ", ")
            plan[.transcribe] = .skipped(reason: "检测到 YouTube 人工字幕（\(langs)），自动跳过转写")
            plan[.alignSegment] = .pending
            plan[.translate] = .pending
            plan[.exportBurn] = .pending
            return plan
        }

        plan[.transcribe] = .pending
        plan[.alignSegment] = .pending
        plan[.translate] = .pending
        plan[.exportBurn] = .pending
        return plan
    }
}

public enum ShellRunner {
    public struct CommandOutput: Sendable {
        public let exitCode: Int32
        public let stdout: String
        public let stderr: String
    }

    private final class AtomicRunState: @unchecked Sendable {
        let lock = NSLock()
        var finished = false
        var outData = Data()
        var errData = Data()
    }

    public static func run(executable: String, arguments: [String], timeoutSeconds: Double = 600) async throws -> CommandOutput {
        try await withCheckedThrowingContinuation { cont in
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: executable)
            proc.arguments = arguments
            let outPipe = Pipe()
            let errPipe = Pipe()
            proc.standardInput = FileHandle.nullDevice
            proc.standardOutput = outPipe
            proc.standardError = errPipe

            let state = AtomicRunState()
            let readGroup = DispatchGroup()

            readGroup.enter()
            DispatchQueue.global(qos: .utility).async {
                let d = outPipe.fileHandleForReading.readDataToEndOfFile()
                state.lock.lock()
                state.outData = d
                state.lock.unlock()
                readGroup.leave()
            }

            readGroup.enter()
            DispatchQueue.global(qos: .utility).async {
                let d = errPipe.fileHandleForReading.readDataToEndOfFile()
                state.lock.lock()
                state.errData = d
                state.lock.unlock()
                readGroup.leave()
            }

            let timer = DispatchSource.makeTimerSource(queue: .global(qos: .utility))
            timer.schedule(deadline: .now() + timeoutSeconds)
            timer.setEventHandler {
                state.lock.lock()
                let shouldKill = !state.finished
                state.lock.unlock()
                if shouldKill && proc.isRunning {
                    proc.terminate()
                }
            }
            timer.resume()

            proc.terminationHandler = { process in
                timer.cancel()
                readGroup.notify(queue: .global(qos: .utility)) {
                    state.lock.lock()
                    let already = state.finished
                    state.finished = true
                    let out = state.outData
                    let err = state.errData
                    state.lock.unlock()
                    guard !already else { return }
                    cont.resume(returning: CommandOutput(
                        exitCode: process.terminationStatus,
                        stdout: String(decoding: out, as: UTF8.self),
                        stderr: String(decoding: err, as: UTF8.self)
                    ))
                }
            }

            do {
                try proc.run()
            } catch {
                timer.cancel()
                state.lock.lock()
                let already = state.finished
                state.finished = true
                state.lock.unlock()
                if !already {
                    cont.resume(throwing: error)
                }
            }
        }
    }

    public static func locateBinary(_ name: String, preferred: String? = nil) -> String? {
        var candidates: [String] = []
        if let preferred, !preferred.isEmpty { candidates.append(preferred) }
        #if !BILINE_OFFLINE_TESTS
        if let appBin = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first {
            candidates.append(appBin.appendingPathComponent("Biline/bin/\(name)").path)
        }
        #endif
        candidates.append(contentsOf: [
            "/opt/homebrew/bin/\(name)",
            "/usr/local/bin/\(name)",
            "/usr/bin/\(name)",
        ])
        for path in candidates where FileManager.default.isExecutableFile(atPath: path) {
            return path
        }
        return nil
    }
}

public enum MediaProbeService {
    public static func probeLocalVideo(videoURL: URL, externalSubtitleURL: URL? = nil) async throws -> MediaProbeResult {
        guard videoURL.isFileURL, externalSubtitleURL?.isFileURL != false else { throw CocoaError(.fileReadUnsupportedScheme) }
        let asset = AVURLAsset(url: videoURL)
        let duration = try await asset.load(.duration)
        let durationSec = max(0, CMTimeGetSeconds(duration))

        let inspection = try await MediaPreflight.inspect(videoURL)

        // Check embedded subtitle tracks via AVAsset or ffprobe
        var embeddedStreams: [String] = []
        if let subTracks = try? await asset.loadTracks(withMediaType: .subtitle), !subTracks.isEmpty {
            for (idx, tr) in subTracks.enumerated() {
                let lang = (try? await tr.load(.languageCode)) ?? "und"
                embeddedStreams.append("track#\(idx) (\(lang))")
            }
        }

        // Auto-detect sidecar subtitle if user did not explicitly drop one
        var resolvedSubURL = externalSubtitleURL
        if resolvedSubURL == nil {
            let base = videoURL.deletingPathExtension()
            for ext in ["ass", "srt", "vtt"] {
                let candidate = base.appendingPathExtension(ext)
                if FileManager.default.fileExists(atPath: candidate.path) {
                    resolvedSubURL = candidate
                    break
                }
            }
        }

        var isBilingual = false
        if let subURL = resolvedSubURL, let parsed = try? SubtitleCodec.parse(fileURL: subURL) {
            isBilingual = parsed.isFullyBilingual
        }

        var probe = MediaProbeResult(
            sourceKind: "local",
            title: videoURL.deletingPathExtension().lastPathComponent,
            videoPath: videoURL.path,
            width: inspection.width,
            height: inspection.height,
            fps: inspection.fps,
            durationSeconds: durationSec.isFinite ? durationSec : 0,
            hasEmbeddedSubtitles: !embeddedStreams.isEmpty,
            embeddedSubtitleStreams: embeddedStreams,
            externalSubtitlePath: resolvedSubURL?.path,
            detectedSubtitleIsBilingual: isBilingual
        )
        probe.inspection = inspection
        return probe
    }

    public static func extractEmbeddedSubtitles(videoURL: URL, outputSRT: URL, ffmpegPath: String? = nil) async throws -> URL {
        guard let ffmpeg = ShellRunner.locateBinary("ffmpeg", preferred: ffmpegPath) else {
            throw NSError(domain: "Biline.Media", code: 10, userInfo: [NSLocalizedDescriptionKey: "未找到 ffmpeg，无法提取内嵌软字幕。"])
        }
        let res = try await ShellRunner.run(
            executable: ffmpeg,
            arguments: ["-y", "-i", videoURL.path, "-map", "0:s:0", outputSRT.path],
            timeoutSeconds: 60
        )
        guard res.exitCode == 0, FileManager.default.fileExists(atPath: outputSRT.path) else {
            throw NSError(domain: "Biline.Media", code: 11, userInfo: [NSLocalizedDescriptionKey: "提取内嵌字幕失败：\(res.stderr.prefix(200))"])
        }
        return outputSRT
    }
}

public enum YouTubeService {
    private static func requireOnlineBuild() throws {
        #if BILINE_OFFLINE_TESTS
        throw URLError(.notConnectedToInternet)
        #endif
    }

    /// Zero-download metadata & subtitle track probe using yt-dlp --dump-single-json --skip-download.
    public static func probeURL(_ urlString: String, ytdlpPath: String? = nil) async throws -> MediaProbeResult {
        try requireOnlineBuild()
        guard let bin = ShellRunner.locateBinary("yt-dlp", preferred: ytdlpPath) else {
            throw NSError(domain: "Biline.YouTube", code: 404, userInfo: [
                NSLocalizedDescriptionKey: "未检测到 yt-dlp。可在「设置 › 本地工具」指定路径，或在终端执行 brew install yt-dlp 后立即启用 YouTube 探测与下载。",
            ])
        }
        let res = try await ShellRunner.run(
            executable: bin,
            arguments: ["--dump-single-json", "--skip-download", "--no-warnings", urlString],
            timeoutSeconds: 45
        )
        guard res.exitCode == 0, let data = res.stdout.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw NSError(domain: "Biline.YouTube", code: 400, userInfo: [
                NSLocalizedDescriptionKey: "YouTube 链接探测失败：\(LogRedactor.redact(String(res.stderr.prefix(240))))",
            ])
        }

        let title = (obj["title"] as? String) ?? "YouTube Video"
        let duration = (obj["duration"] as? Double) ?? Double((obj["duration"] as? Int) ?? 0)
        let width = (obj["width"] as? Int) ?? 1920
        let height = (obj["height"] as? Int) ?? 1080
        let fps = (obj["fps"] as? Double) ?? 30.0
        let manualMap = (obj["subtitles"] as? [String: Any]) ?? [:]
        let autoMap = (obj["automatic_captions"] as? [String: Any]) ?? [:]

        return MediaProbeResult(
            sourceKind: "youtube",
            title: title,
            sourceURL: urlString,
            width: width,
            height: height,
            fps: fps,
            durationSeconds: duration,
            youtubeManualSubs: Array(manualMap.keys).sorted(),
            youtubeAutoSubs: Array(autoMap.keys).sorted()
        )
    }

    /// Resumable download (.part preserved on interrupt) + optional manual subtitle fetch.
    public static func downloadVideoAndSubs(
        urlString: String,
        into directory: URL,
        preferredSubLang: String? = "en",
        ytdlpPath: String? = nil
    ) async throws -> (videoURL: URL, subtitleURL: URL?) {
        try requireOnlineBuild()
        guard let bin = ShellRunner.locateBinary("yt-dlp", preferred: ytdlpPath) else {
            throw NSError(domain: "Biline.YouTube", code: 404, userInfo: [NSLocalizedDescriptionKey: "未检测到 yt-dlp。"])
        }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let template = directory.appendingPathComponent("source.%(ext)s").path
        var args = [
            "--continue",
            "--no-playlist",
            "-f", "bestvideo[ext=mp4]+bestaudio[ext=m4a]/best[ext=mp4]/best",
            "--merge-output-format", "mp4",
            "-o", template,
        ]
        if let lang = preferredSubLang, !lang.isEmpty {
            args.append(contentsOf: ["--write-subs", "--sub-langs", "\(lang),en.*,zh.*", "--sub-format", "vtt/srt/best"])
        }
        args.append(urlString)

        let res = try await ShellRunner.run(executable: bin, arguments: args, timeoutSeconds: 900)
        guard res.exitCode == 0 else {
            throw NSError(domain: "Biline.YouTube", code: 500, userInfo: [
                NSLocalizedDescriptionKey: "下载中断（已保留 .part 断点，可随时重试）：\(LogRedactor.redact(String(res.stderr.prefix(260))))",
            ])
        }

        let files = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        guard let video = files.first(where: { ["mp4", "mov", "mkv", "webm"].contains($0.pathExtension.lowercased()) }) else {
            throw NSError(domain: "Biline.YouTube", code: 501, userInfo: [NSLocalizedDescriptionKey: "下载完成但未找到视频文件。"])
        }
        let sub = files.first(where: { ["vtt", "srt", "ass"].contains($0.pathExtension.lowercased()) })
        return (video, sub)
    }
}

// MARK: - Fast Native PCM Waveform & Energy VAD Extractor

public enum WaveformExtractor {
    public static func extract(from videoURL: URL, bucketsPerSecond: Double = 40.0) async throws -> WaveformData {
        let asset = AVURLAsset(url: videoURL)
        let duration = try await asset.load(.duration)
        let durationSec = max(0.1, CMTimeGetSeconds(duration))
        let audioTracks = try await asset.loadTracks(withMediaType: .audio)
        guard let track = audioTracks.first else {
            return WaveformData(durationSeconds: durationSec, samplesPerSecond: bucketsPerSecond, peaks: Array(repeating: 0.05, count: max(10, Int(durationSec * bucketsPerSecond))))
        }

        let reader = try AVAssetReader(asset: asset)
        let sampleRate = 16_000.0
        let outputSettings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: sampleRate,
            AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false,
        ]
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: outputSettings)
        output.alwaysCopiesSampleData = true
        reader.add(output)
        guard reader.startReading() else {
            throw reader.error ?? NSError(domain: "Biline.Waveform", code: 1, userInfo: [NSLocalizedDescriptionKey: "音频波形读取启动失败"])
        }

        let samplesPerBucket = max(1, Int((sampleRate / bucketsPerSecond).rounded()))
        var peaks: [Float] = []
        peaks.reserveCapacity(Int(durationSec * bucketsPerSecond) + 16)
        var currentMax: Float = 0
        var countInBucket = 0
        var scratchInt16: [Int16] = []

        while let sampleBuffer = output.copyNextSampleBuffer() {
            if Task.isCancelled { reader.cancelReading(); throw CancellationError() }
            guard let blockBuffer = CMSampleBufferGetDataBuffer(sampleBuffer) else { continue }
            let totalBytes = CMBlockBufferGetDataLength(blockBuffer)
            let validBytes = totalBytes - (totalBytes % MemoryLayout<Int16>.size)
            guard validBytes >= MemoryLayout<Int16>.size else { continue }

            let sampleCount = validBytes / MemoryLayout<Int16>.size
            if scratchInt16.count < sampleCount {
                scratchInt16 = [Int16](repeating: 0, count: max(sampleCount, 8_192))
            }
            let copyStatus = scratchInt16.withUnsafeMutableBytes { rawBuf -> OSStatus in
                guard let dst = rawBuf.baseAddress else { return -1 }
                return CMBlockBufferCopyDataBytes(blockBuffer, atOffset: 0, dataLength: validBytes, destination: dst)
            }
            guard copyStatus == kCMBlockBufferNoErr else { continue }
            for i in 0..<sampleCount {
                let amp = abs(Float(scratchInt16[i])) / 32768.0
                if amp > currentMax { currentMax = amp }
                countInBucket += 1
                if countInBucket >= samplesPerBucket {
                    peaks.append(currentMax)
                    currentMax = 0
                    countInBucket = 0
                }
            }
        }
        if countInBucket > 0 { peaks.append(currentMax) }

        // Normalize peaks & detect speech energy regions for magnetic snapping
        let globalMax = max(0.05, peaks.max() ?? 1.0)
        let normalized = peaks.map { min(1.0, $0 / globalMax) }
        let speechRegions = detectEnergyVAD(peaks: normalized, bucketsPerSecond: bucketsPerSecond)
        return WaveformData(durationSeconds: durationSec, samplesPerSecond: bucketsPerSecond, peaks: normalized, speechRegionsMs: speechRegions)
    }

    private static func detectEnergyVAD(peaks: [Float], bucketsPerSecond: Double, threshold: Float = 0.14) -> [(Int, Int)] {
        var regions: [(Int, Int)] = []
        var activeStart: Int?
        var silentRun = 0
        let maxSilentBuckets = Int(0.22 * bucketsPerSecond)

        for (i, p) in peaks.enumerated() {
            if p >= threshold {
                if activeStart == nil { activeStart = i }
                silentRun = 0
            } else if activeStart != nil {
                silentRun += 1
                if silentRun >= maxSilentBuckets {
                    let endIdx = i - silentRun
                    if let s = activeStart, endIdx > s {
                        let sMs = Int(Double(s) / bucketsPerSecond * 1000.0)
                        let eMs = Int(Double(endIdx) / bucketsPerSecond * 1000.0)
                        if eMs - sMs >= 160 {
                            regions.append((sMs, eMs))
                        }
                    }
                    activeStart = nil
                    silentRun = 0
                }
            }
        }
        if let s = activeStart, peaks.count > s {
            let sMs = Int(Double(s) / bucketsPerSecond * 1000.0)
            let eMs = Int(Double(peaks.count) / bucketsPerSecond * 1000.0)
            if eMs - sMs >= 160 { regions.append((sMs, eMs)) }
        }
        return regions
    }
}
