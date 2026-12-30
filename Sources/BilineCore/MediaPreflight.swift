import AVFoundation
import CoreVideo
import CryptoKit
import Foundation

/// A consent is scoped to one version of one input. It is never persisted on a
/// project or reused by a later export sheet.
public struct SDRConsent: Sendable {
    fileprivate let stamp: MediaStamp
    fileprivate let signal: VideoSignal
}

public struct MediaStamp: Hashable, Sendable, Codable {
    let file: String
    let device: UInt64
    let inode: UInt64
    let size: UInt64
    let modified: Date
    let contentDigest: Data?

    public init(_ url: URL) throws {
        guard url.isFileURL else { throw CocoaError(.fileReadUnsupportedScheme) }
        let local = url.standardizedFileURL.resolvingSymlinksInPath()
        let attrs = try FileManager.default.attributesOfItem(atPath:local.path)
        guard attrs[.type] as? FileAttributeType == .typeRegular,
              let stamp = attrs[.modificationDate] as? Date,
              let disk = attrs[.systemNumber] as? NSNumber,
              let item = attrs[.systemFileNumber] as? NSNumber,
              let bytes = attrs[.size] as? NSNumber else { throw CocoaError(.fileReadUnknown) }
        file = local.path
        device = disk.uint64Value
        inode = item.uint64Value
        size = bytes.uint64Value
        modified = stamp
        contentDigest = try Self.fingerprint(url: local, size: bytes.uint64Value)
    }

    private static func fingerprint(url: URL, size: UInt64) throws -> Data {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        var leSize = size.littleEndian
        withUnsafeBytes(of: &leSize) { hasher.update(bufferPointer: $0) }
        if size <= 2_097_152 {
            while true {
                let chunk = try handle.read(upToCount: 65_536) ?? Data()
                if chunk.isEmpty { break }
                hasher.update(data: chunk)
            }
        } else {
            let window: UInt64 = 65_536
            for offset in [UInt64(0), size / 2 - window / 2, size - window] {
                try handle.seek(toOffset: offset)
                if let chunk = try handle.read(upToCount: Int(window)), !chunk.isEmpty {
                    hasher.update(data: chunk)
                }
            }
        }
        return Data(hasher.finalize())
    }
}

public struct VideoSignal: Hashable, Codable, Sendable {
    public let primaries: String?
    public let transfer: String?
    public let bitDepth: Int?
    public let hdrFlag: Bool

    public var isHDR: Bool {
        let value = (transfer ?? "").uppercased()
        return hdrFlag || value.contains("2084") || value.contains("PQ") || value.contains("HLG")
    }

    public var isWideGamut: Bool {
        let value = (primaries ?? "").uppercased()
        return value.contains("P3") || value.contains("2020")
    }

    public var requiresSDRConsent: Bool { isHDR || isWideGamut || (bitDepth ?? 0) > 8 }

    public var label: String {
        var parts = [String]()
        if isHDR {
            let t = (transfer ?? "").uppercased()
            parts.append(t.contains("HLG") ? "HDR · HLG" : (t.contains("2084") || t.contains("PQ") ? "HDR · PQ" : "HDR"))
        }
        if let p = primaries {
            if p.contains("2020") { parts.append("BT.2020") }
            else if p.contains("P3") { parts.append("P3") }
            else if p.contains("709") { parts.append("Rec.709") }
        }
        if let bitDepth { parts.append("\(bitDepth) 位") }
        return parts.isEmpty ? "色彩标记不完整" : parts.joined(separator:" · ")
    }

    public var disclosure: String {
        if isHDR { return "HDR 高光和亮度可能变化。输出为 SDR Rec.709，不保留 HDR。" }
        if isWideGamut { return "广色域颜色可能变化。输出为 SDR Rec.709，不保留源色域。" }
        if (bitDepth ?? 0) > 8 { return "高位深素材将经过 8 位绘制。输出为 SDR Rec.709，无法保留原始精度。" }
        return "输出为 SDR Rec.709。"
    }
}

public struct MediaInspection: Hashable, Codable, Sendable {
    public let stamp: MediaStamp
    public let codec: String
    public let sourceFourCC: UInt32
    public let width: Int
    public let height: Int
    public let fps: Double
    public let bitrate: Double?
    public let signal: VideoSignal
    public let audioChannels: Int?
    public let audioRate: Int?
    public let videoIssue: String?
    public let audioIssue: String?
    public let videoCode: Int?
    public let audioCode: Int?
    // Video can start after zero or finish before the final audio sample.
    public internal(set) var videoStartSeconds: Double? = nil
    public internal(set) var videoDurationSeconds: Double? = nil
    public var canBurn: Bool { videoIssue == nil && audioIssue == nil }
    public var audioSummary: String {
        if audioIssue != nil { return "音轨解码失败" }
        guard let audioChannels else { return "无音轨" }
        let channels = audioChannels > 0 ? "\(audioChannels) 声道" : "有音轨"
        return channels + (audioRate.map { " · \($0) Hz" } ?? "")
    }

    public var summary: String { "\(codec) · \(width)×\(height) · \(signal.label) · \(audioSummary)" }
    public var consent: SDRConsent { SDRConsent(stamp:stamp, signal:signal) }
    public func isCurrent(_ url: URL) -> Bool { (try? MediaStamp(url)) == stamp }

    public func validate(for url: URL, consent: SDRConsent?) throws {
        guard isCurrent(url) else { throw MediaPreflightError.sourceChanged }
        if let issue = videoIssue ?? audioIssue {
            throw NSError(domain: AVFoundationErrorDomain, code: videoCode ?? audioCode ?? -11800,
                          userInfo:[NSLocalizedDescriptionKey:issue])
        }
        if let consent, consent.stamp != stamp || consent.signal != signal {
            throw MediaPreflightError.sourceChanged
        }
        if signal.requiresSDRConsent && consent == nil { throw MediaPreflightError.needsSDRConsent }
    }
}

public enum MediaPreflightError: LocalizedError, Equatable {
    case sourceChanged, needsSDRConsent, missingVideo, cannotDecode
    public var errorDescription: String? {
        switch self {
        case .sourceChanged: return "源文件已变化，请重新预检并确认本次交付。"
        case .needsSDRConsent: return "请确认本次导出为 SDR Rec.709，原始 HDR、色域或位深可能无法保留。"
        case .missingVideo: return "未找到可读取的视频轨道。仍可单独导入字幕文件。"
        case .cannotDecode: return "未能解码有效的音视频样本。"
        }
    }
}

public enum MediaPreflight {
    public static func inspect(_ url: URL) async throws -> MediaInspection {
        try Task.checkCancellation()
        let stamp = try MediaStamp(url)
        let asset = AVURLAsset(url:url)
        guard let video = try await asset.loadTracks(withMediaType:.video).first else {
            throw MediaPreflightError.missingVideo
        }
        let size = try await video.load(.naturalSize)
        let transform = try await video.load(.preferredTransform)
        let display = size.applying(transform)
        guard display.width.isFinite, display.height.isFinite, abs(display.width) > 0, abs(display.height) > 0,
              abs(display.width) <= 65_536, abs(display.height) <= 65_536 else { throw MediaPreflightError.missingVideo }
        let width = Int(abs(display.width).rounded())
        let height = Int(abs(display.height).rounded())
        let nominal = try await video.load(.nominalFrameRate)
        let rate = try await video.load(.estimatedDataRate)
        let formats = try await video.load(.formatDescriptions)
        let flags = try await video.load(.mediaCharacteristics)
        let subtype = formats.first.map { CMFormatDescriptionGetMediaSubType($0) } ?? 0
        let codec = codecName(subtype)
        let signal = inspectSignal(formats, hdr:flags.contains(.containsHDRVideo), codec:codec)
        var videoIssue: String?
        var videoCode: Int?
        var audioIssue: String?
        var audioCode: Int?
        var channels: Int?
        var sampleRate: Int?
        var videoStart: Double?
        var videoDuration: Double?
        do {
            let range = try await video.load(.timeRange)
            if range.start.isNumeric { videoStart = range.start.seconds }
            if range.duration.isNumeric, range.duration.seconds > 0 { videoDuration = range.duration.seconds }
            let output = AVAssetReaderVideoCompositionOutput(videoTracks:[video], videoSettings:[
                kCVPixelBufferPixelFormatTypeKey as String:kCVPixelFormatType_32BGRA
            ])
            let composition = AVMutableVideoComposition(propertiesOf:asset)
            composition.renderSize = CGSize(width:max(2, width & ~1), height:max(2, height & ~1))
            composition.frameDuration = SubtitleBurner.deliveryFrameDuration(Double(nominal))
            output.videoComposition = composition
            try decodeFirst(asset:asset, output:output, range:range, video:true)
        } catch is CancellationError { throw CancellationError() }
        catch {
            videoCode = (error as NSError).code
            videoIssue = "\(codec) 首帧解码失败（\(videoCode ?? 0)）。可先处理字幕，或另备可解码的 H.264 / HEVC 源片。"
        }
        try Task.checkCancellation()
        do {
            if let track = try await asset.loadTracks(withMediaType:.audio).first {
                channels = 0
                let descriptions = try await track.load(.formatDescriptions)
                if let first = descriptions.first, let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(first) {
                    channels = Int(asbd.pointee.mChannelsPerFrame)
                    let hz = asbd.pointee.mSampleRate
                    if hz.isFinite && hz > 0 && hz < 10_000_000 { sampleRate = Int(hz.rounded()) }
                }
                let range = try await track.load(.timeRange)
                let output = AVAssetReaderTrackOutput(track:track, outputSettings:[
                    AVFormatIDKey:kAudioFormatLinearPCM, AVLinearPCMBitDepthKey:16,
                    AVLinearPCMIsFloatKey:false, AVLinearPCMIsBigEndianKey:false,
                    AVLinearPCMIsNonInterleaved:false
                ])
                try decodeFirst(asset:asset,output:output,range:range,video:false)
            }
        } catch is CancellationError { throw CancellationError() }
        catch {
            audioCode = (error as NSError).code
            audioIssue = "首条音轨无法解码（\(audioCode ?? 0)）。为避免输出无声成片，已暂停烧录。"
        }
        guard try MediaStamp(url) == stamp else { throw MediaPreflightError.sourceChanged }
        return MediaInspection(stamp:stamp,codec:codec,sourceFourCC:subtype,width:width,height:height,
                               fps:nominal.isFinite && nominal > 0 ? Double(nominal) : 24,
                               bitrate:rate.isFinite && rate > 0 ? Double(rate) : nil,signal:signal,
                               audioChannels:channels,audioRate:sampleRate,videoIssue:videoIssue,
                               audioIssue:audioIssue,videoCode:videoCode,audioCode:audioCode,
                               videoStartSeconds:videoStart,videoDurationSeconds:videoDuration)
    }

    private static func decodeFirst(asset: AVAsset, output: AVAssetReaderOutput,
                                    range: CMTimeRange, video: Bool) throws {
        let reader = try AVAssetReader(asset:asset)
        guard reader.canAdd(output) else { throw MediaPreflightError.cannotDecode }
        output.alwaysCopiesSampleData = false
        reader.add(output)
        let duration = CMTime(seconds:1,preferredTimescale:600)
        reader.timeRange = CMTimeRange(start:range.start.isNumeric ? range.start : .zero, duration:duration)
        guard reader.startReading() else { throw reader.error ?? MediaPreflightError.cannotDecode }
        defer { if reader.status == .reading { reader.cancelReading() } }
        for _ in 0..<16 {
            try Task.checkCancellation()
            guard let sample = output.copyNextSampleBuffer() else { break }
            if video {
                if let image = CMSampleBufferGetImageBuffer(sample), CVPixelBufferGetWidth(image) > 0 { return }
            } else if CMSampleBufferGetNumSamples(sample) > 0,
                      CMSampleBufferGetTotalSampleSize(sample) > 0 { return }
        }
        throw reader.error ?? MediaPreflightError.cannotDecode
    }

    private static func codecName(_ code: UInt32) -> String {
        let bytes = [24,16,8,0].map { UInt8(truncatingIfNeeded:code >> $0) }
        let raw = String(bytes:bytes,encoding:.ascii)?.trimmingCharacters(in:.whitespacesAndNewlines) ?? ""
        switch raw {
        case "vp09","VP90": return "VP9"
        case "av01": return "AV1"
        case "avc1","avc3": return "H.264"
        case "hev1","hvc1": return "HEVC"
        case "dvh1","dvhe": return "Dolby Vision"
        case "ap4h","ap4x","apch","apcn","apcs","apco": return "ProRes"
        case "png": return "PNG"
        default: return raw.isEmpty || code == 0 ? "未知编码" : raw
        }
    }

    private static func inspectSignal(_ formats: [CMFormatDescription], hdr: Bool, codec: String) -> VideoSignal {
        var primaries: String?
        var transfer: String?
        var depth: Int?
        var marked = hdr || codec == "Dolby Vision"
        for d in formats {
            let p = CMFormatDescriptionGetExtension(d,extensionKey:kCMFormatDescriptionExtension_ColorPrimaries) as? String
            let t = CMFormatDescriptionGetExtension(d,extensionKey:kCMFormatDescriptionExtension_TransferFunction) as? String
            let bits = CMFormatDescriptionGetExtension(d,extensionKey:kCMFormatDescriptionExtension_BitsPerComponent) as? NSNumber
            if primaries == nil || p?.contains("P3") == true || p?.contains("2020") == true { primaries = p }
            if transfer == nil || t?.contains("2084") == true || t?.contains("HLG") == true { transfer = t }
            if let bits { depth = max(depth ?? 0,bits.intValue) }
            if CMFormatDescriptionGetExtension(d,extensionKey:kCMFormatDescriptionExtension_MasteringDisplayColorVolume) != nil {
                marked = true
            }
        }
        return VideoSignal(primaries:primaries,transfer:transfer,bitDepth:depth,hdrFlag:marked)
    }
}
