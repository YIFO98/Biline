import Foundation
import AVFoundation
import CoreGraphics
import CoreText
import CoreVideo
import VideoToolbox
import AppKit

// MARK: - Shared CoreText Bilingual Subtitle Renderer (1:1 Parity Between Live Preview & Hardware Burn-in)

public enum SubtitleFrameRenderer {

    public static func cgColor(fromHex hex: String, alpha: CGFloat = 1.0) -> CGColor {
        let clean = hex.trimmingCharacters(in: CharacterSet(charactersIn: "#"))
        guard clean.count == 6, let val = UInt64(clean, radix: 16) else {
            return CGColor(srgbRed: 0.96, green: 0.95, blue: 0.93, alpha: alpha)
        }
        let r = CGFloat((val >> 16) & 0xFF) / 255.0
        let g = CGFloat((val >> 8) & 0xFF) / 255.0
        let b = CGFloat(val & 0xFF) / 255.0
        return CGColor(srgbRed: r, green: g, blue: b, alpha: alpha)
    }

    /// Optical extents are measured in output pixels, relative to the text pen.
    /// The natural extent is the ink width before any automatic shrink.
    struct RenderedLine {
        let text: String
        let style: TrackStyle
        let baseSize: CGFloat
        let fontSize: CGFloat
        let naturalOpticalWidth: CGFloat
        let typographicWidth: CGFloat
        let opticalMinX: CGFloat
        let opticalWidth: CGFloat
        let outlinePadding: CGFloat
        let ascent: CGFloat
        let descent: CGFloat
        var height: CGFloat { ascent + descent }
        var naturalWidthWithOutline: CGFloat { naturalOpticalWidth + outlinePadding }
        var widthWithOutline: CGFloat { opticalWidth + outlinePadding }
    }

    /// Shared by the burn and inspection paths. Additional shrinking is opt-in per cue.
    static func lineLayout(_ text: String, style: TrackStyle, scale: CGFloat,
                           maxWidth: CGFloat, fit: Bool) -> RenderedLine {
        let base = max(14, CGFloat(style.fontSizeAt1080p) * scale)
        let outline = 2 * max(0, CGFloat(style.outlineWidth)) * scale
        var size = base
        var natural: CGFloat = 0
        for step in 0...64 {
            let font = SegmentationAndQC.resolveNSFont(name:style.fontName, size:size, weight:style.fontWeight)
            let attrs: [NSAttributedString.Key:Any] = [.font:font, .kern:CGFloat(style.letterSpacing) * scale]
            let line = CTLineCreateWithAttributedString(NSAttributedString(string:text,attributes:attrs))
            var ascent: CGFloat = 0, descent: CGFloat = 0
            let advance = CGFloat(CTLineGetTypographicBounds(line, &ascent, &descent, nil))
            // Full-width punctuation, italic overhangs and kerning can put the
            // ink far from the middle of the advance. A blank line has no ink.
            let ink = CTLineGetBoundsWithOptions(line, .useGlyphPathBounds)
            let hasInk = !ink.isEmpty && ink.minX.isFinite && ink.width.isFinite
            let width = hasInk ? ink.width : advance
            if step == 0 { natural = width }
            if width + (fit ? outline : 0) <= maxWidth || size <= (fit ? 8 : base * 0.78) || step == 64 {
                return RenderedLine(text: text, style: style, baseSize: base, fontSize: size,
                                    naturalOpticalWidth: natural, typographicWidth: advance,
                                    opticalMinX: hasInk ? ink.minX : 0, opticalWidth: width,
                                    outlinePadding: outline, ascent: ascent, descent: descent)
            }
            size = max(8,size * 0.94)
        }
        preconditionFailure("Unreachable layout loop")
    }

    public static func drawCue(
        _ cue: SubtitleCue,
        in ctx: CGContext,
        canvasSize: CGSize,
        preset: SubtitleStylePreset,
        mode: SubtitleExportMode = .bilingual,
        fitToSafeWidth: Bool = false
    ) {
        let scale = min(canvasSize.width, canvasSize.height) / 1080.0
        let resolved = SubtitleCodec.resolveVisibleTracks(for: cue, preset: preset, mode: mode)
        guard resolved.isVisible else { return }

        let placement = SubtitlePlacement(canvas: canvasSize, preset: preset)
        let maxWidth = placement.layoutWidth(fit: fitToSafeWidth)
        let effectiveBottomAt1080p = max(12.0, min(720.0, preset.bottomMarginAt1080p + (cue.verticalOffsetAt1080p ?? 0.0)))
        let bottomMargin = CGFloat(effectiveBottomAt1080p) * scale
        let gap = CGFloat(preset.lineSpacing) * scale

        func layout(_ text: String, style: TrackStyle) -> RenderedLine {
            Self.lineLayout(text,style:style,scale:scale,maxWidth:maxWidth,fit:fitToSafeWidth)
        }

        var bottomLine: RenderedLine?
        var topLine: RenderedLine?
        if resolved.hasBottom { bottomLine = layout(resolved.bottomText, style: preset.originalBottom) }
        if resolved.hasTop { topLine = layout(resolved.topText, style: preset.chineseTop) }

        // Optional background pill ONLY if explicitly enabled (default is false: 无黑底)
        if preset.hasBackgroundBox && preset.backgroundOpacity > 0.01 {
            let contentWidth = max(bottomLine?.opticalWidth ?? 0, topLine?.opticalWidth ?? 0)
            let boxW = contentWidth + 28 * scale
            let boxH = (bottomLine?.height ?? 0) + (topLine?.height ?? 0) + ((bottomLine != nil && topLine != nil) ? gap : 0) + 18 * scale
            let boxRect = CGRect(
                x: placement.origin(for: contentWidth) - 14 * scale,
                y: bottomMargin - 9 * scale,
                width: boxW,
                height: boxH
            )
            ctx.saveGState()
            let path = CGPath(roundedRect: boxRect, cornerWidth: 10 * scale, cornerHeight: 10 * scale, transform: nil)
            ctx.addPath(path)
            ctx.setFillColor(cgColor(fromHex: "#141312", alpha: CGFloat(preset.backgroundOpacity)))
            ctx.fillPath()
            ctx.restoreGState()
        }

        func drawRenderedLine(_ item: RenderedLine, baselineY: CGFloat) {
            let x = placement.origin(for: item.opticalWidth) - item.opticalMinX
            let font = SegmentationAndQC.resolveNSFont(name: item.style.fontName, size: item.fontSize, weight: item.style.fontWeight)
            let outlinePx = CGFloat(item.style.outlineWidth) * scale
            let strokePct = outlinePx > 0.1 ? (outlinePx / item.fontSize * 100.0 * 2.2) : 0
            let fillColor = NSColor(cgColor: cgColor(fromHex: item.style.colorHex)) ?? .white
            let strokeColor = NSColor(cgColor: cgColor(fromHex: item.style.outlineColorHex)) ?? .darkGray

            ctx.saveGState()
            ctx.textMatrix = .identity

            // Pass 1: Soft shadow + outer crisp stroke (for high contrast on bright scenes without black box)
            if item.style.shadowDepth > 0.05 {
                let sDepth = CGFloat(item.style.shadowDepth) * scale
                ctx.setShadow(
                    offset: CGSize(width: 0, height: -sDepth * 0.7),
                    blur: sDepth * 1.9,
                    color: cgColor(fromHex: "#12100E", alpha: 0.85)
                )
            }
            if strokePct > 0 {
                let strokeAttrs: [NSAttributedString.Key: Any] = [
                    .font: font,
                    .kern: CGFloat(item.style.letterSpacing) * scale,
                    .strokeColor: strokeColor,
                    .strokeWidth: strokePct,
                ]
                let strokeLine = CTLineCreateWithAttributedString(NSAttributedString(string: item.text, attributes: strokeAttrs))
                ctx.textPosition = CGPoint(x: x, y: baselineY)
                CTLineDraw(strokeLine, ctx)
            }

            // Pass 2: Clean crisp fill on top
            ctx.setShadow(offset: .zero, blur: 0, color: nil)
            let fillAttrs: [NSAttributedString.Key: Any] = [
                .font: font,
                .kern: CGFloat(item.style.letterSpacing) * scale,
                .foregroundColor: fillColor,
            ]
            let fillLine = CTLineCreateWithAttributedString(NSAttributedString(string: item.text, attributes: fillAttrs))
            ctx.textPosition = CGPoint(x: x, y: baselineY)
            CTLineDraw(fillLine, ctx)
            ctx.restoreGState()
        }

        var cursorY = bottomMargin
        if let bot = bottomLine {
            drawRenderedLine(bot, baselineY: cursorY + bot.descent)
            cursorY += bot.height + gap
        }
        if let top = topLine {
            drawRenderedLine(top, baselineY: cursorY + top.descent)
        }
    }
}

// MARK: - Native Apple Silicon Hardware Hard-Sub Burner (CoreText + VideoToolbox, DaVinci Resolve Ready)

public enum BurnCodec: String, Codable, CaseIterable, Sendable {
    case h264 = "h264"
    case hevc = "hevc"
    case prores422LT = "prores422lt"

    public var label: String {
        switch self {
        case .h264: return "H.264 通用硬件编码 (.mp4)"
        case .hevc: return "HEVC (H.265) 4K 省空间 (.mp4)"
        case .prores422LT: return "Apple ProRes 422 LT 母带 (.mov)"
        }
    }

    public var fileExtension: String {
        self == .prores422LT ? "mov" : "mp4"
    }
}

public enum BurnDeliveryPreset: String, Codable, CaseIterable, Sendable, Identifiable {
    case universalMP4 = "universal_mp4"
    case compactHEVC = "compact_hevc"
    case resolveProResMOV = "resolve_prores_mov"

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .universalMP4: return "通用成片 · MP4"
        case .compactHEVC: return "4K 省空间 · MP4"
        case .resolveProResMOV: return "达芬奇母带 · MOV"
        }
    }

    public var badge: String {
        switch self {
        case .universalMP4: return "默认推荐"
        case .compactHEVC: return "高效压缩"
        case .resolveProResMOV: return "剪辑中间片"
        }
    }

    public var subtitle: String {
        switch self {
        case .universalMP4: return "H.264 广泛兼容，老设备/网页/剪辑通用"
        case .compactHEVC: return "H.265 高效编码，同画质比 H.264 省约 35%–45% 体积"
        case .resolveProResMOV: return "ProRes 422 LT 剪辑中间片，直进达芬奇最丝滑（体积大）"
        }
    }

    public var codec: BurnCodec {
        switch self {
        case .universalMP4: return .h264
        case .compactHEVC: return .hevc
        case .resolveProResMOV: return .prores422LT
        }
    }

    public var fileExtension: String { codec.fileExtension }

    public static func fromLegacyCodecString(_ raw: String) -> BurnDeliveryPreset {
        switch raw.lowercased() {
        case "hevc", "compact_hevc": return .compactHEVC
        case "prores", "prores422lt", "resolve_prores_mov": return .resolveProResMOV
        default: return .universalMP4
        }
    }
}

public struct BurnCustomOptions: Codable, Hashable, Sendable {
    public var fitCueIDs: Set<UUID>? = nil
    public var bitrateMultiplier: Double // 0.75 (紧凑) | 1.0 (标准) | 1.4 (高画质)
    public var normalizeAudioForNLE: Bool // true: transcode to clean 48kHz AAC / LPCM for 100% DaVinci compatibility

    public init(bitrateMultiplier: Double = 1.0, normalizeAudioForNLE: Bool = true) {
        self.bitrateMultiplier = bitrateMultiplier
        self.normalizeAudioForNLE = normalizeAudioForNLE
    }
}

public struct BurnTimeEstimate: Hashable, Sendable {
    public var estimatedSecondsLow: Double
    public var estimatedSecondsHigh: Double
    public var estimatedFileSizeMB: Double
    public var totalFrames: Int

    public var formattedDurationRange: String {
        let mid = (estimatedSecondsLow + estimatedSecondsHigh) / 2.0
        if mid < 60 {
            return "约 \(max(2, Int(mid.rounded()))) 秒"
        }
        let loMin = max(1, Int((estimatedSecondsLow / 60.0).rounded(.down)))
        let hiMin = max(loMin, Int((estimatedSecondsHigh / 60.0).rounded(.up)))
        if loMin == hiMin {
            let secs = Int(mid.rounded()) % 60
            return secs >= 10 ? "约 \(loMin) 分 \(secs) 秒" : "约 \(loMin) 分钟"
        }
        return "约 \(loMin)–\(hiMin) 分钟"
    }

    public var formattedFileSize: String {
        if estimatedFileSizeMB >= 1024 {
            return String(format: "约 %.1f GB", estimatedFileSizeMB / 1024.0)
        }
        return String(format: "约 %.0f MB", max(1.0, estimatedFileSizeMB))
    }
}

public struct BurnProgressMetrics: Codable, Sendable {
    public var progress: Double
    public var renderedFrames: Int
    public var totalFrames: Int
    public var fps: Double
    public var etaSeconds: Double?

    public var formattedETA: String? {
        guard let eta = etaSeconds, eta.isFinite, eta >= 1 else { return nil }
        let s = Int(eta.rounded())
        if s < 60 { return "剩余约 \(s) 秒" }
        let m = s / 60
        let r = s % 60
        return r > 0 ? "剩余约 \(m) 分 \(r) 秒" : "剩余约 \(m) 分钟"
    }
}

public struct BurnResult: Sendable {
    public var outputURL: URL
    public var frameCount: Int
    public var elapsedSeconds: Double
    public var engineUsed: String
    public var audioStrategy: String
    /// Identity and encoding parameters captured before control returns to the publisher.
    public let stagedStamp: MediaStamp?
    let encodedWidth: Int
    let encodedHeight: Int
    let encodedFPS: Double
    let encodedCodec: BurnCodec
    let encodedAudio: Bool

    func matches(_ inspection: MediaInspection) -> Bool {
        let expectedCodec: String
        switch encodedCodec {
        case .h264: expectedCodec = "H.264"
        case .hevc: expectedCodec = "HEVC"
        case .prores422LT: expectedCodec = "ProRes"
        }
        // Frame duration metadata may be quantized by the muxer. Allow one frame, never a truncated track.
        guard let duration = inspection.videoDurationSeconds,
              abs(duration * encodedFPS - Double(frameCount)) <= 1.01 else { return false }
        return stagedStamp == inspection.stamp && encodedWidth == inspection.width
            && encodedHeight == inspection.height && abs(encodedFPS - inspection.fps) < 0.1
            && encodedCodec.fileExtension == outputURL.pathExtension.lowercased()
            && expectedCodec == inspection.codec && (!encodedAudio || inspection.audioChannels != nil)
    }
}

public enum SubtitleBurner {

    /// Safely replaces the source video after a verified hard-subtitle burn:
    /// 1. Confirms the newly burned video exists and is non-empty (>= 1 KB) before touching the source.
    /// 2. Moves the original video into Biline's user-configurable Trash folder (or macOS Trash when `bilineTrashDir == nil`) so it stays 100% recoverable.
    /// 3. Renames the burned output cleanly to the original filename (removing `_硬字幕` suffix when in the same directory).
    @discardableResult
    public static func replaceOriginalMovingToTrash(
        originalURL: URL,
        burnedURL: URL
    ) throws -> URL {
        try replaceOriginalMovingToBilineTrash(
            originalURL: originalURL,
            burnedURL: burnedURL,
            bilineTrashDir: nil
        ).outputURL
    }

    public static func replaceOriginalMovingToBilineTrash(
        originalURL: URL,
        burnedURL: URL,
        bilineTrashDir: URL?,
        expectedOriginalStamp: MediaStamp? = nil,
        expectedBurnedStamp: MediaStamp? = nil,
        reservedTrashURL: URL? = nil
    ) throws -> (outputURL: URL, trashedOriginalURL: URL?, originalByteSize: Int64) {
        let fm = FileManager.default
        let stdOrig = originalURL.standardizedFileURL
        let stdBurned = burnedURL.standardizedFileURL
        guard stdOrig != stdBurned else { return (stdBurned, nil, 0) }

        guard fm.fileExists(atPath: stdBurned.path),
              let attrs = try? fm.attributesOfItem(atPath: stdBurned.path),
              let size = attrs[.size] as? NSNumber,
              size.int64Value >= 1024 else {
            throw NSError(domain: "Biline.Burn", code: 91, userInfo: [
                NSLocalizedDescriptionKey: "成片校验未通过（文件缺失或过小），已取消清理并完整保留原视频。",
            ])
        }
        if let expectedBurnedStamp {
            guard let liveBurnedStamp = try? MediaStamp(stdBurned), liveBurnedStamp == expectedBurnedStamp else {
                throw ExportDestination.ExportError.destinationChanged
            }
        }
        if let expectedOriginalStamp {
            guard fm.fileExists(atPath: stdOrig.path),
                  let liveOrigStamp = try? MediaStamp(stdOrig),
                  liveOrigStamp == expectedOriginalStamp else {
                throw MediaPreflightError.sourceChanged
            }
        }

        var movedOriginalURL: URL? = nil
        var origBytes: Int64 = 0
        if fm.fileExists(atPath: stdOrig.path) {
            origBytes = ((try? fm.attributesOfItem(atPath: stdOrig.path)[.size]) as? NSNumber)?.int64Value ?? 0
            if let trashDir = bilineTrashDir {
                try fm.createDirectory(at: trashDir, withIntermediateDirectories: true)
                let stamp = Int(Date().timeIntervalSince1970)
                let baseName = stdOrig.deletingPathExtension().lastPathComponent
                let origExt = stdOrig.pathExtension
                var dest = trashDir.appendingPathComponent("\(stamp)_\(baseName)").appendingPathExtension(origExt)
                var suffix = 2
                while fm.fileExists(atPath: dest.path) {
                    dest = trashDir.appendingPathComponent("\(stamp)_\(baseName)_\(suffix)").appendingPathExtension(origExt)
                    suffix += 1
                }
                if let reservedTrashURL {
                    guard MediaStamp.samePath(reservedTrashURL.deletingLastPathComponent(), trashDir),
                          SQLiteStore.isVacantAfterMove(reservedTrashURL) else {
                        throw ExportDestination.ExportError.destinationChanged
                    }
                    dest = reservedTrashURL
                }
                if let expectedOriginalStamp, (try? MediaStamp(stdOrig)) != expectedOriginalStamp {
                    throw MediaPreflightError.sourceChanged
                }
                if let expectedBurnedStamp, (try? MediaStamp(stdBurned)) != expectedBurnedStamp {
                    throw ExportDestination.ExportError.destinationChanged
                }
                try fm.moveItem(at: stdOrig, to: dest)
                movedOriginalURL = dest
            } else {
                try fm.trashItem(at: stdOrig, resultingItemURL: nil)
            }
        }

        if let target = preferredURLAfterMove(original: stdOrig, burned: stdBurned),
           SQLiteStore.isVacantAfterMove(target),
           (try? fm.moveItem(at: stdBurned, to: target)) != nil {
            return (target, movedOriginalURL, origBytes)
        }
        // Renaming is cosmetic. If the slot was occupied, retain the actual delivered URL.
        return (stdBurned, movedOriginalURL, origBytes)
    }

    /// The move journal and normal cleanup must agree about all possible final names.
    static func preferredURLAfterMove(original: URL, burned: URL) -> URL? {
        let ext = burned.pathExtension.isEmpty ? original.pathExtension : burned.pathExtension
        let parent = burned.deletingLastPathComponent()
        if MediaStamp.samePath(original.deletingLastPathComponent(), parent) {
            let proposed = original.deletingPathExtension().appendingPathExtension(ext)
            return MediaStamp.samePath(proposed, burned) ? nil : proposed
        }
        let suffix = "_硬字幕"
        let stem = burned.deletingPathExtension().lastPathComponent
        guard stem.hasSuffix(suffix), stem.count > suffix.count else { return nil }
        return parent.appendingPathComponent(String(stem.dropLast(suffix.count))).appendingPathExtension(ext)
    }

    /// Checks whether a given ffmpeg binary actually includes the libass `ass` / `subtitles` filter.
    public static func ffmpegSupportsLibass(ffmpegPath: String? = nil) async -> Bool {
        guard let bin = ShellRunner.locateBinary("ffmpeg", preferred: ffmpegPath),
              let res = try? await ShellRunner.run(executable: bin, arguments: ["-hide_banner", "-filters"], timeoutSeconds: 8) else {
            return false
        }
        return res.stdout.contains(" subtitles ") || res.stdout.contains(" ass ")
    }

    /// Computes a visually-transparent VideoToolbox hardware bitrate floor scaled by resolution, framerate, and source codec.
    /// Prevents severe quality loss when re-encoding hyper-compressed 4K AV1/VP9 sources (e.g. 2.6 Mbps YouTube 4K AV1) via single-pass hardware H.264/HEVC.
    public static func recommendedVideoBitrateBps(
        width: Int,
        height: Int,
        fps: Double,
        codec: BurnCodec,
        sourceBitrateBps: Double? = nil,
        sourceCodecFourCC: FourCharCode? = nil,
        bitrateMultiplier: Double = 1.0
    ) -> Double {
        let safeW = max(320, width)
        let safeH = max(240, height)
        let safeFPS = max(12.0, min(120.0, fps > 0 ? fps : 24.0))
        let pixelScale = Double(safeW * safeH) / (1920.0 * 1080.0)
        let fpsScale = pow(safeFPS / 24.0, 0.72)
        let workloadScale = max(0.35, pixelScale * fpsScale)
        let mult = max(0.5, min(2.0, bitrateMultiplier))

        if codec == .prores422LT {
            return 82_000_000.0 * workloadScale
        }

        // Detect high-efficiency source codecs (AV1 / VP9 / HEVC) whose nominal bitrate is far below single-pass HW H.264/HEVC needs
        let av1Code: FourCharCode = 0x61763031 // 'av01'
        let vp9Code: FourCharCode = 0x76703039 // 'vp09'
        let hevc1Code: FourCharCode = kCMVideoCodecType_HEVC
        let hevc2Code: FourCharCode = 0x68657631 // 'hev1'
        let isUltraEfficientSource = (sourceCodecFourCC == av1Code || sourceCodecFourCC == vp9Code)
        let isHEVCSource = (sourceCodecFourCC == hevc1Code || sourceCodecFourCC == hevc2Code)

        switch codec {
        case .h264:
            // Balanced transparent 1-pass HW H.264 floor: ~6.0 Mbps @ 1080p24, ~10.7 Mbps @ 1440p24, ~24 Mbps @ 4K24
            // (avoids 4K AV1 blur while preventing 5-7x file bloat on 800MB YouTube 4K talking-head clips!)
            let qualityFloor = 6_000_000.0 * workloadScale
            let sourceFactor: Double = isUltraEfficientSource ? 2.6 : (isHEVCSource ? 1.45 : 1.18)
            let fromSource = (sourceBitrateBps ?? 0) * sourceFactor
            let base = max(qualityFloor, fromSource)
            return min(110_000_000.0, max(4_000_000.0, base * mult))
        case .hevc:
            // Balanced transparent 1-pass HW HEVC floor: ~3.75 Mbps @ 1080p24, ~6.7 Mbps @ 1440p24, ~15 Mbps @ 4K24
            let qualityFloor = 3_750_000.0 * workloadScale
            let sourceFactor: Double = isUltraEfficientSource ? 1.85 : (isHEVCSource ? 1.18 : 0.85)
            let fromSource = (sourceBitrateBps ?? 0) * sourceFactor
            let base = max(qualityFloor, fromSource)
            return min(85_000_000.0, max(2_800_000.0, base * mult))
        case .prores422LT:
            return 82_000_000.0 * workloadScale
        }
    }

    /// Estimates Apple Silicon VideoToolbox + CoreText hardware burn-in duration and output file size.
    public static func estimateBurn(
        width: Int,
        height: Int,
        fps: Double,
        durationSeconds: Double,
        sourceBitrateBps: Double? = nil,
        preset: BurnDeliveryPreset = .universalMP4,
        options: BurnCustomOptions = BurnCustomOptions()
    ) -> BurnTimeEstimate {
        let safeW = max(320, width)
        let safeH = max(240, height)
        let safeFPS = max(12.0, min(120.0, fps > 0 ? fps : 24.0))
        let safeDur = max(1.0, durationSeconds)
        let frames = max(1, Int((safeDur * safeFPS).rounded()))
        let totalPixels = Double(safeW) * Double(safeH) * Double(frames)

        // Calibrated against real Apple Silicon M-series CoreText + VideoToolbox throughput
        // (3840x2160 x 192 frames = 1.59B px in ~2.79s HEVC / ~3.02s H.264 -> ~527M–571M px/sec).
        let throughputHighPxPerSec: Double
        let throughputLowPxPerSec: Double
        switch preset {
        case .universalMP4:
            throughputHighPxPerSec = 570_000_000
            throughputLowPxPerSec = 430_000_000
        case .compactHEVC:
            throughputHighPxPerSec = 590_000_000
            throughputLowPxPerSec = 450_000_000
        case .resolveProResMOV:
            throughputHighPxPerSec = 500_000_000
            throughputLowPxPerSec = 360_000_000
        }

        let lowSec = max(1.5, totalPixels / throughputHighPxPerSec)
        let highSec = max(lowSec + 1.0, totalPixels / throughputLowPxPerSec)

        let videoBitrateBps = recommendedVideoBitrateBps(
            width: safeW,
            height: safeH,
            fps: safeFPS,
            codec: preset.codec,
            sourceBitrateBps: sourceBitrateBps,
            bitrateMultiplier: options.bitrateMultiplier
        )
        let audioBitrateBps: Double = (preset == .resolveProResMOV) ? 1_536_000 : 256_000
        let estMB = ((videoBitrateBps + audioBitrateBps) * safeDur) / (8.0 * 1024.0 * 1024.0)

        return BurnTimeEstimate(
            estimatedSecondsLow: lowSec,
            estimatedSecondsHigh: highSec,
            estimatedFileSizeMB: estMB,
            totalFrames: frames
        )
    }

    static func deliveryFrameDuration(_ fps: Double) -> CMTime {
        let safe = fps.isFinite && fps > 0 ? min(fps, 240) : 24
        for scale: Int32 in [24_000, 30_000, 48_000, 60_000, 120_000] {
            if abs(safe - Double(scale) / 1_001) < 0.01 {
                return CMTime(value: 1_001, timescale: scale)
            }
        }
        return CMTime(value: 1, timescale: max(15, Int32(safe.rounded())))
    }

    /// Use the same constant-rate clock, half-frame EOF rule and rounded millisecond
    /// timestamps as BurnTransfer. Checking the first possible frame is enough, even
    /// for long programmes and fractional frame rates.
    struct FrameWindow {
        let start: Double
        let end: Double?
        let step: CMTime?

        init(media: MediaInspection?, duration: Double?, fps: Double?) {
            let origin = media?.videoStartSeconds ?? 0
            start = origin
            let span = media?.videoDurationSeconds ?? duration
            end = span.flatMap { $0.isFinite && $0 > 0 ? origin + $0 : nil }
            step = (media?.fps ?? fps).flatMap {
                $0.isFinite && $0 > 0 ? SubtitleBurner.deliveryFrameDuration($0) : nil
            }
        }

        func hasFrame(from startMs: Int, until endMs: Int) -> Bool {
            guard endMs > startMs, Double(endMs) > (start * 1000).rounded() else { return false }
            guard let step else {
                return end.map { Double(startMs) < $0 * 1000 } ?? true
            }
            // Start one candidate before the nominal lower bound to account for rounding.
            let index = max(0, floor((Double(startMs) / 1000 - start) / step.seconds) - 1)
            for delta in 0...2 {
                let frame = index + Double(delta)
                let time = start + frame * Double(step.value) / Double(step.timescale)
                if let end, frame > 0 && time + step.seconds * 0.5 >= end { return false }
                let stamp = (time * 1000).rounded()
                if stamp >= Double(startMs) { return stamp < Double(endMs) }
            }
            return false
        }
    }

    /// Primary native Apple Silicon hardware burn-in pipeline:
    /// AVAssetReader (BGRA upright frames + clean 48kHz PCM/AAC audio) -> CoreText bilingual overlay ->
    /// AVAssetWriter (VideoToolbox H.264 / HEVC / ProRes 422 LT + Rec.709 tags + faststart for 100% DaVinci Resolve compatibility).
    public static func burnHardSubtitlesNative(
        sourceVideoURL: URL,
        outputVideoURL: URL,
        cues: [SubtitleCue],
        preset: SubtitleStylePreset,
        mode: SubtitleExportMode = .bilingual,
        codec: BurnCodec = .h264,
        options: BurnCustomOptions = BurnCustomOptions(),
        sdrConsent: SDRConsent? = nil,
        expectedSourceStamp: MediaStamp? = nil,
        allowOverwrite: Bool = false,
        preparedDestination: ExportDestination? = nil,
        deferPublishToStagingURL: URL? = nil,
        requireVisibleCues: Bool = false,
        encodingSession: BurnEncodingSession? = nil,
        onWaiting: (@Sendable () -> Void)? = nil,
        onProgress: (@Sendable (Double) -> Void)? = nil,
        onMetrics: (@Sendable (BurnProgressMetrics) -> Void)? = nil
    ) async throws -> BurnResult {
        try Task.checkCancellation()
        let destination = try preparedDestination ?? ExportDestination(url: outputVideoURL, protecting: [sourceVideoURL])
        if let expectedSourceStamp {
            guard let liveStamp = try? MediaStamp(sourceVideoURL), liveStamp == expectedSourceStamp else {
                throw MediaPreflightError.sourceChanged
            }
        }
        let startWall = Date()
        let inspection = try await MediaPreflight.inspect(sourceVideoURL)
        if let expectedSourceStamp, inspection.stamp != expectedSourceStamp {
            throw MediaPreflightError.sourceChanged
        }
        try inspection.validate(for:sourceVideoURL, consent:sdrConsent)
        try Task.checkCancellation()
        let needsSubtitles = requireVisibleCues || !cues.isEmpty
        let visibleSortedCues = TaskLifecycleGuards.resolveDelivery(
            cues: cues, preset: preset, mode: mode, includesVideo: true, includeASS: false,
            mediaDurationSeconds: inspection.videoDurationSeconds, media: inspection
        ).cues
        if needsSubtitles && visibleSortedCues.isEmpty {
            throw burnError("没有字幕能落到视频输出帧，请检查轨道开关和字幕起止时间。")
        }

        let directory = outputVideoURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let stage = try EncodingStage(parent: directory)
        defer { try? stage.retire() }
        let staging = stage.file(codec)
        let request = FrameEncodingRequest(
            source: sourceVideoURL, inspection: inspection, cues: visibleSortedCues, style: preset,
            mode: mode, codec: codec, options: options, needsSubtitles: needsSubtitles, stage: stage
        )
        let session = encodingSession ?? (BurnEncodingSession.workerURL != nil ? BurnEncodingSession() : nil)
        let result: EncodedFrames
        if let session {
            result = try await session.render(request, onProgress: onProgress, onMetrics: onMetrics, onWaiting: onWaiting)
        } else {
            // Standalone consumers linking only BilineCore have no Biline executable.
            // Both application entry points explicitly require a worker session.
            result = try await encodeFrames(request) { metrics in
                onProgress?(metrics.progress)
                onMetrics?(metrics)
            }
        }
        let sealedStamp = result.stamp
        try Task.checkCancellation()
        guard inspection.isCurrent(sourceVideoURL) else { throw MediaPreflightError.sourceChanged }
        if let expectedSourceStamp {
            guard let liveStamp = try? MediaStamp(sourceVideoURL), liveStamp == expectedSourceStamp else {
                throw MediaPreflightError.sourceChanged
            }
        }
        try stage.verify()
        guard session?.isCancelled != true else { throw CancellationError() }
        // A foreign file arriving in either slot must never become this encoder's output.
        let stagedStamp: MediaStamp?
        try Task.checkCancellation()
        guard try MediaStamp(staging) == sealedStamp else {
            throw ExportDestination.ExportError.stagedArtifactChanged(outputVideoURL.lastPathComponent)
        }
        if let deferredStaging = deferPublishToStagingURL {
            try destination.validateReadyForPublish(allowOverwrite: allowOverwrite)
            try FileManager.default.moveItem(at: staging, to: deferredStaging)
            stagedStamp = try sealedStamp.verifiedAfterRename(to: deferredStaging)
        } else {
            try destination.publish(staging, allowOverwrite: allowOverwrite)
            stagedStamp = nil
        }
        onProgress?(1.0)

        return BurnResult(
            outputURL: outputVideoURL, frameCount: result.frames,
            elapsedSeconds: Date().timeIntervalSince(startWall),
            engineUsed: "Native CoreText + VideoToolbox (\(codec.rawValue.uppercased()))",
            audioStrategy: result.audioStrategy, stagedStamp: stagedStamp,
            encodedWidth: result.width, encodedHeight: result.height, encodedFPS: result.fps,
            encodedCodec: codec, encodedAudio: result.hasAudio
        )
    }

    /// The isolated encoder receives no delivery URL, overwrite permission or project state.
    static func encodeFrames(
        _ request: FrameEncodingRequest, onMetrics: (@Sendable (BurnProgressMetrics) -> Void)?
    ) async throws -> EncodedFrames {
        let sourceVideoURL = request.source
        let visibleSortedCues = request.cues
        let needsSubtitles = request.needsSubtitles
        let codec = request.codec, options = request.options
        let mode = request.mode, preset = request.style
        let staging = request.stage.file(codec)
        let startWall = Date()
        let asset = AVURLAsset(url: sourceVideoURL)
        let duration = try await asset.load(.duration)
        let durationSec = max(0.01, CMTimeGetSeconds(duration))
        guard let videoTrack = try await asset.loadTracks(withMediaType: .video).first else {
            throw NSError(domain: "Biline.Burner", code: 1, userInfo: [NSLocalizedDescriptionKey: "源视频不含视频轨道"])
        }
        let naturalSize = try await videoTrack.load(.naturalSize)
        let preferredTransform = try await videoTrack.load(.preferredTransform)
        let nominalFPS = try await videoTrack.load(.nominalFrameRate)
        let estimatedBitrate = try await videoTrack.load(.estimatedDataRate)
        let videoFormatDescs = (try? await videoTrack.load(.formatDescriptions)) ?? []
        let sourceVideoFourCC: FourCharCode? = videoFormatDescs.first.map { CMFormatDescriptionGetMediaSubType($0) }
        let transformed = naturalSize.applying(preferredTransform)
        let width = max(2, Int(abs(transformed.width).rounded()) & ~1)
        let height = max(2, Int(abs(transformed.height).rounded()) & ~1)
        let canvasSize = CGSize(width: width, height: height)

        let reader = try AVAssetReader(asset: asset)
        let videoOutputSettings: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
        ]
        // Use AVMutableVideoComposition so rotated/VFR footage renders upright at constant frame duration (DaVinci friendly)
        let videoComposition = AVMutableVideoComposition(propertiesOf: asset)
        videoComposition.renderSize = canvasSize
        let fpsDouble = Double(nominalFPS > 0 ? nominalFPS : 24)
        let frameDuration = deliveryFrameDuration(fpsDouble)
        let outputFPS = 1.0 / frameDuration.seconds
        let fpsValue = Int(outputFPS.rounded())
        // Keep the original PTS for the resampler. Setting frameDuration alone
        // only caps the compositor's rate and can still leave gaps on VFR input.
        videoComposition.frameDuration = frameDuration
        let trackRange = try await videoTrack.load(.timeRange)
        let expectedTotalFrames = max(1, Int((durationSec * outputFPS).rounded()))

        let readerVideoOutput = AVAssetReaderVideoCompositionOutput(videoTracks: [videoTrack], videoSettings: videoOutputSettings)
        readerVideoOutput.videoComposition = videoComposition
        readerVideoOutput.alwaysCopiesSampleData = false
        guard reader.canAdd(readerVideoOutput) else { throw burnError("无法读取视频轨道") }
        reader.add(readerVideoOutput)

        let fileType: AVFileType = (codec == .prores422LT) ? .mov : .mp4
        let writer = try AVAssetWriter(outputURL: staging, fileType: fileType)
        writer.shouldOptimizeForNetworkUse = (fileType == .mp4)

        let colorProps: [String: Any] = [
            AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2,
            AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2,
            AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2,
        ]

        let videoWriterSettings: [String: Any]
        switch codec {
        case .h264:
            let targetBitrate = Int(recommendedVideoBitrateBps(
                width: width,
                height: height,
                fps: fpsDouble,
                codec: .h264,
                sourceBitrateBps: estimatedBitrate > 0 ? Double(estimatedBitrate) : nil,
                sourceCodecFourCC: sourceVideoFourCC,
                bitrateMultiplier: options.bitrateMultiplier
            ).rounded())
            videoWriterSettings = [
                AVVideoCodecKey: AVVideoCodecType.h264,
                AVVideoWidthKey: width,
                AVVideoHeightKey: height,
                AVVideoColorPropertiesKey: colorProps,
                AVVideoCompressionPropertiesKey: [
                    AVVideoAverageBitRateKey: targetBitrate,
                    AVVideoProfileLevelKey: AVVideoProfileLevelH264HighAutoLevel,
                    AVVideoAllowFrameReorderingKey: true,
                    AVVideoExpectedSourceFrameRateKey: Int(fpsValue),
                    AVVideoMaxKeyFrameIntervalKey: Int(fpsValue) * 2,
                ],
            ]
        case .hevc:
            let targetBitrate = Int(recommendedVideoBitrateBps(
                width: width,
                height: height,
                fps: fpsDouble,
                codec: .hevc,
                sourceBitrateBps: estimatedBitrate > 0 ? Double(estimatedBitrate) : nil,
                sourceCodecFourCC: sourceVideoFourCC,
                bitrateMultiplier: options.bitrateMultiplier
            ).rounded())
            videoWriterSettings = [
                AVVideoCodecKey: AVVideoCodecType.hevc,
                AVVideoWidthKey: width,
                AVVideoHeightKey: height,
                AVVideoColorPropertiesKey: colorProps,
                AVVideoCompressionPropertiesKey: [
                    AVVideoAverageBitRateKey: targetBitrate,
                    AVVideoProfileLevelKey: kVTProfileLevel_HEVC_Main_AutoLevel as String,
                    AVVideoAllowFrameReorderingKey: true,
                    AVVideoExpectedSourceFrameRateKey: Int(fpsValue),
                    AVVideoMaxKeyFrameIntervalKey: Int(fpsValue) * 2,
                ],
            ]
        case .prores422LT:
            videoWriterSettings = [
                AVVideoCodecKey: AVVideoCodecType.proRes422LT,
                AVVideoWidthKey: width,
                AVVideoHeightKey: height,
                AVVideoColorPropertiesKey: colorProps,
            ]
        }

        let videoInput = AVAssetWriterInput(mediaType: .video, outputSettings: videoWriterSettings)
        videoInput.mediaTimeScale = frameDuration.timescale >= 1_000 ? frameDuration.timescale : frameDuration.timescale * 1_000
        videoInput.expectsMediaDataInRealTime = false
        let adaptorAttrs: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: width,
            kCVPixelBufferHeightKey as String: height,
        ]
        let pixelBufferAdaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: videoInput,
            sourcePixelBufferAttributes: adaptorAttrs
        )
        guard writer.canAdd(videoInput) else { throw burnError("无法写入视频轨道") }
        writer.add(videoInput)

        // Audio setup: clean 48kHz Stereo AAC (MP4) or 48kHz 16-bit LPCM (ProRes MOV) guarantees 100% DaVinci Resolve import!
        let audioTracks = try await asset.loadTracks(withMediaType: .audio)
        var readerAudioOutput: AVAssetReaderTrackOutput?
        var audioInput: AVAssetWriterInput?
        var audioStrategy = "无音轨"

        if let audioTrack = audioTracks.first {
            let formatDescs = (try? await audioTrack.load(.formatDescriptions)) ?? []
            let firstDesc = formatDescs.first
            let sourceSubType: FourCharCode = firstDesc.map { CMFormatDescriptionGetMediaSubType($0) } ?? 0
            let sourceIsAAC = (sourceSubType == kAudioFormatMPEG4AAC)
            let mustTranscode = (codec == .prores422LT) || options.normalizeAudioForNLE || !sourceIsAAC

            if mustTranscode {
                var stereoLayout = AudioChannelLayout()
                memset(&stereoLayout, 0, MemoryLayout<AudioChannelLayout>.size)
                stereoLayout.mChannelLayoutTag = kAudioChannelLayoutTag_Stereo
                let layoutData = Data(bytes: &stereoLayout, count: MemoryLayout<AudioChannelLayout>.size)

                let pcmReadSettings: [String: Any] = [
                    AVFormatIDKey: kAudioFormatLinearPCM,
                    AVSampleRateKey: 48_000,
                    AVNumberOfChannelsKey: 2,
                    AVChannelLayoutKey: layoutData,
                    AVLinearPCMBitDepthKey: 16,
                    AVLinearPCMIsFloatKey: false,
                    AVLinearPCMIsBigEndianKey: false,
                    AVLinearPCMIsNonInterleaved: false,
                ]
                let aOut = AVAssetReaderTrackOutput(track: audioTrack, outputSettings: pcmReadSettings)
                aOut.alwaysCopiesSampleData = false

                let audioWriteSettings: [String: Any]
                if codec == .prores422LT {
                    audioWriteSettings = [
                        AVFormatIDKey: kAudioFormatLinearPCM,
                        AVSampleRateKey: 48_000,
                        AVNumberOfChannelsKey: 2,
                        AVChannelLayoutKey: layoutData,
                        AVLinearPCMBitDepthKey: 16,
                        AVLinearPCMIsFloatKey: false,
                        AVLinearPCMIsBigEndianKey: false,
                        AVLinearPCMIsNonInterleaved: false,
                    ]
                    audioStrategy = "48kHz 16-bit LPCM（达芬奇母带标准）"
                } else {
                    audioWriteSettings = [
                        AVFormatIDKey: kAudioFormatMPEG4AAC,
                        AVSampleRateKey: 48_000,
                        AVNumberOfChannelsKey: 2,
                        AVChannelLayoutKey: layoutData,
                        AVEncoderBitRateKey: 256_000,
                    ]
                    audioStrategy = "48kHz 立体声 AAC 256k（达芬奇全兼容）"
                }

                let aIn = AVAssetWriterInput(mediaType: .audio, outputSettings: audioWriteSettings)
                aIn.expectsMediaDataInRealTime = false
                if reader.canAdd(aOut) && writer.canAdd(aIn) {
                    reader.add(aOut)
                    writer.add(aIn)
                    readerAudioOutput = aOut
                    audioInput = aIn
                }
            } else {
                let aOut = AVAssetReaderTrackOutput(track: audioTrack, outputSettings: nil)
                let aIn = AVAssetWriterInput(mediaType: .audio, outputSettings: nil, sourceFormatHint: firstDesc)
                aIn.expectsMediaDataInRealTime = false
                if reader.canAdd(aOut) && writer.canAdd(aIn) {
                    reader.add(aOut)
                    writer.add(aIn)
                    readerAudioOutput = aOut
                    audioInput = aIn
                    audioStrategy = "原生 AAC 无损直通"
                }
            }
            guard readerAudioOutput != nil, audioInput != nil else {
                throw burnError("不能转换源音轨，已停止导出以免生成无声视频。")
            }
        }

        try Task.checkCancellation()
        guard reader.startReading() else {
            throw reader.error ?? NSError(domain: "Biline.Burner", code: 2, userInfo: [NSLocalizedDescriptionKey: "AVAssetReader 启动失败"])
        }
        guard writer.startWriting() else {
            reader.cancelReading()
            throw writer.error ?? NSError(domain: "Biline.Burner", code: 3, userInfo: [NSLocalizedDescriptionKey: "AVAssetWriter 启动失败"])
        }
        writer.startSession(atSourceTime: .zero)

        let sortedCues = visibleSortedCues
        // Match Rec.709 colorimetry so subtitle-bearing frames never shift gamma or color vs clean video frames
        let colorSpace = CGColorSpace(name: CGColorSpace.itur_709) ?? CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue

        let transfer = BurnTransfer(
            reader: reader, writer: writer, videoOutput: readerVideoOutput, videoInput: videoInput,
            adaptor: pixelBufferAdaptor, audioOutput: readerAudioOutput, audioInput: audioInput,
            frameDuration: frameDuration, trackRange: trackRange, needsSubtitles: needsSubtitles
        ) { sample, pts, adaptor, currentFrames, cueCursor in
            guard pts.isNumeric, let source = CMSampleBufferGetImageBuffer(sample) else {
                throw burnError("视频帧缺少图像或时间戳")
            }
            let ptsMs = Int((pts.seconds * 1000).rounded())
            while cueCursor < sortedCues.count && sortedCues[cueCursor].endMs <= ptsMs {
                cueCursor += 1
            }
            var frame = source
            let active = cueCursor < sortedCues.count && sortedCues[cueCursor].startMs <= ptsMs
            if active {
                guard let pool = adaptor.pixelBufferPool else { throw burnError("缺少视频帧缓冲池") }
                var buffer: CVPixelBuffer?
                guard CVPixelBufferPoolCreatePixelBuffer(nil, pool, &buffer) == kCVReturnSuccess,
                      let dst = buffer else { throw burnError("无法分配字幕视频帧") }
                try renderFrame(source: source, destination: dst, width: width, height: height,
                                colorSpace: colorSpace, bitmapInfo: bitmapInfo, cue: sortedCues[cueCursor],
                                canvasSize: canvasSize, preset: preset, mode: mode,
                                fitToSafeWidth: options.fitCueIDs?.contains(sortedCues[cueCursor].id) == true)
                frame = dst
            }
            guard adaptor.append(frame, withPresentationTime: pts) else {
                throw burnError("视频帧写入失败")
            }
            if currentFrames.isMultiple(of: 12) {
                let frac = min(0.99, max(0.0, pts.seconds / durationSec))
                let elapsed = max(0.05, Date().timeIntervalSince(startWall))
                let curFPS = Double(currentFrames) / elapsed
                let remaining = max(0, expectedTotalFrames - currentFrames)
                onMetrics?(BurnProgressMetrics(
                    progress: frac, renderedFrames: currentFrames, totalFrames: expectedTotalFrames,
                    fps: curFPS, etaSeconds: curFPS > 1 ? Double(remaining) / curFPS : nil
                ))
            }
            return active
        }
        let (frameCount, sealedStamp) = try await transfer.run()
        return EncodedFrames(frames: frameCount, stamp: sealedStamp, width: width, height: height,
                             fps: outputFPS, hasAudio: readerAudioOutput != nil, audioStrategy: audioStrategy)
    }

    private static func renderFrame(
        source: CVPixelBuffer, destination: CVPixelBuffer, width: Int, height: Int,
        colorSpace: CGColorSpace, bitmapInfo: UInt32, cue: SubtitleCue,
        canvasSize: CGSize, preset: SubtitleStylePreset, mode: SubtitleExportMode, fitToSafeWidth: Bool
    ) throws {
        guard CVPixelBufferLockBaseAddress(source, .readOnly) == kCVReturnSuccess else {
            throw burnError("无法读取视频帧")
        }
        defer { CVPixelBufferUnlockBaseAddress(source, .readOnly) }
        guard CVPixelBufferLockBaseAddress(destination, []) == kCVReturnSuccess else {
            throw burnError("无法锁定字幕视频帧")
        }
        defer { CVPixelBufferUnlockBaseAddress(destination, []) }
        let srcStride = CVPixelBufferGetBytesPerRow(source)
        let dstStride = CVPixelBufferGetBytesPerRow(destination)
        guard let src = CVPixelBufferGetBaseAddress(source),
              let dst = CVPixelBufferGetBaseAddress(destination),
              min(srcStride, dstStride) >= width * 4,
              min(CVPixelBufferGetHeight(source), CVPixelBufferGetHeight(destination)) >= height,
              let ctx = CGContext(data: dst, width: width, height: height, bitsPerComponent: 8,
                                  bytesPerRow: dstStride, space: colorSpace, bitmapInfo: bitmapInfo)
        else { throw burnError("无法创建字幕绘图上下文") }
        for row in 0..<height {
            memcpy(dst.advanced(by: row * dstStride), src.advanced(by: row * srcStride), width * 4)
        }
        SubtitleFrameRenderer.drawCue(cue, in: ctx, canvasSize: canvasSize, preset: preset, mode: mode,
                                      fitToSafeWidth: fitToSafeWidth)
        CVBufferPropagateAttachments(source, destination)
    }
}

private func burnError(_ message: String) -> NSError {
    NSError(domain: "Biline.Burner", code: 4, userInfo: [NSLocalizedDescriptionKey: message])
}

/// The reader, writer and their inputs/outputs are transferred to one serial queue.
/// Only run() and cancel() enter from outside. Neither touches media objects off queue.
private final class BurnTransfer: @unchecked Sendable {
    typealias Render = @Sendable (CMSampleBuffer, CMTime, AVAssetWriterInputPixelBufferAdaptor, Int, inout Int) throws -> Bool
    private let queue = DispatchQueue(label: "com.dyifoo.biline.burn.transfer", qos: .userInitiated)
    private let reader: AVAssetReader
    private let writer: AVAssetWriter
    private let videoOutput: AVAssetReaderVideoCompositionOutput
    private let videoInput: AVAssetWriterInput
    private let adaptor: AVAssetWriterInputPixelBufferAdaptor
    private let audioOutput: AVAssetReaderTrackOutput?
    private let audioInput: AVAssetWriterInput?
    private let render: Render
    private let frameDuration: CMTime
    private let trackRange: CMTimeRange
    private var held: CMSampleBuffer?
    private var upcoming: CMSampleBuffer?
    private var reachedEOF = false
    private var continuation: CheckedContinuation<(Int, MediaStamp), Error>?
    private var videoDone = false
    private var audioDone = false
    private var cancelled = false
    private var finishing = false
    private var frames = 0
    private var cueCursor = 0
    private let needsSubtitles: Bool
    private var wroteSubtitleFrame = false

    init(reader: AVAssetReader, writer: AVAssetWriter, videoOutput: AVAssetReaderVideoCompositionOutput,
         videoInput: AVAssetWriterInput, adaptor: AVAssetWriterInputPixelBufferAdaptor,
         audioOutput: AVAssetReaderTrackOutput?, audioInput: AVAssetWriterInput?,
         frameDuration: CMTime, trackRange: CMTimeRange, needsSubtitles: Bool, render: @escaping Render) {
        self.needsSubtitles = needsSubtitles
        self.frameDuration = frameDuration
        self.trackRange = trackRange
        self.reader = reader
        self.writer = writer
        self.videoOutput = videoOutput
        self.videoInput = videoInput
        self.adaptor = adaptor
        self.audioOutput = audioOutput
        self.audioInput = audioInput
        self.audioDone = audioInput == nil
        self.render = render
    }

    func run() async throws -> (Int, MediaStamp) {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                queue.async { [self] in
                    self.continuation = continuation
                    if cancelled { fail(CancellationError()); return }
                    videoInput.requestMediaDataWhenReady(on: queue) { [weak self] in self?.drain(video: true) }
                    audioInput?.requestMediaDataWhenReady(on: queue) { [weak self] in self?.drain(video: false) }
                    watchForFailure()
                }
            }
        } onCancel: {
            self.cancel()
        }
    }

    private func cancel() {
        queue.async { [self] in
            cancelled = true
            if !finishing { fail(CancellationError()) }
        }
    }

    // A failed encoder might never signal readiness again, and under rapid back-to-back
    // hardware sessions AVAssetWriterInput can occasionally miss a readiness wake-up edge.
    private var finalStatusPolls = 0

    private func watchForFailure() {
        guard continuation != nil else { return }
        defer {
            if continuation != nil {
                queue.asyncAfter(deadline: .now() + .milliseconds(250)) { [weak self] in self?.watchForFailure() }
            }
        }
        if finishing {
            // Finalization may legitimately take minutes on a slow volume. Never stop a
            // writing encoder on elapsed time. Recover only a missing terminal notification.
            switch writer.status {
            case .completed, .failed, .cancelled:
                finalStatusPolls += 1
                if finalStatusPolls >= 4 { completeFinishedWriter() }
            default:
                finalStatusPolls = 0
            }
            return
        }
        if writer.status == .failed || reader.status == .failed {
            fail(writer.error ?? reader.error ?? burnError("媒体读写中断"))
            return
        }
        if !videoDone && videoInput.isReadyForMoreMediaData {
            drain(video: true)
            if continuation == nil || finishing { return }
        }
        if !audioDone, let audioInput, audioInput.isReadyForMoreMediaData {
            drain(video: false)
            if continuation == nil || finishing { return }
        }
    }

    private func drain(video: Bool) {
        dispatchPrecondition(condition: .onQueue(queue))
        guard continuation != nil, !finishing, !(video ? videoDone : audioDone),
              let input = video ? videoInput : audioInput else { return }
        do {
            // Yield regularly to the other track and cancellation, even if the writer stays ready.
            for _ in 0..<12 {
                guard input.isReadyForMoreMediaData else { return }
                let hasSample = try autoreleasepool { () throws -> Bool in
                    if video {
                        return try nextVideoFrame()
                    } else {
                        guard let sample = audioOutput?.copyNextSampleBuffer() else { return false }
                        guard input.append(sample) else { throw burnError("音频写入失败") }
                    }
                    return true
                }
                if !hasSample {
                    guard reader.status != .failed, reader.status != .cancelled else {
                        throw reader.error ?? burnError("源媒体读取中断")
                    }
                    input.markAsFinished()
                    if video { videoDone = true } else { audioDone = true }
                    if videoDone && audioDone { finish() }
                    return
                }
            }
            queue.async { [weak self] in self?.drain(video: video) }
        } catch {
            fail(writer.error ?? reader.error ?? error)
        }
    }

    // Sample the source at exact rational timestamps. Retain at most the current
    // and next source frames. Draw the subtitle at the *output* time even when
    // holding an image across a gap. Never fill a read error with stale frames.
    private func nextVideoFrame() throws -> Bool {
        let start = trackRange.start.isNumeric ? trackRange.start : .zero
        let time = start + CMTimeMultiply(frameDuration, multiplier: Int32(frames))
        while !reachedEOF {
            if upcoming == nil {
                upcoming = videoOutput.copyNextSampleBuffer()
                if reader.status == .failed || reader.status == .cancelled {
                    throw reader.error ?? burnError("源视频读取中断")
                }
            }
            guard let next = upcoming else { reachedEOF = true; break }
            let nextTime = CMSampleBufferGetPresentationTimeStamp(next)
            guard nextTime.isNumeric else { throw burnError("视频帧时间戳无效") }
            if nextTime > time && held != nil { break }
            held = next
            upcoming = nil
        }
        guard let sample = held else { return false }
        if reachedEOF {
            let lastTime = CMSampleBufferGetPresentationTimeStamp(sample)
            let duration = CMSampleBufferGetDuration(sample)
            let end = trackRange.end.isNumeric ? trackRange.end : lastTime + (duration.isNumeric ? duration : frameDuration)
            // Track edits are commonly quantized at 600 Hz. A sub-tick
            // rounding difference at EOF must not manufacture another frame.
            if frames > 0 && time.seconds + frameDuration.seconds * 0.5 >= end.seconds {
                held = nil
                return false
            }
        }
        if try render(sample, time, adaptor, frames + 1, &cueCursor) {
            wroteSubtitleFrame = true
        }
        frames += 1
        return true
    }

    private func finish() {
        guard frames > 0, reader.status == .completed else {
            fail(reader.error ?? burnError("未完整读取视频轨道"))
            return
        }
        guard !needsSubtitles || wroteSubtitleFrame else {
            fail(burnError("实际写入的视频帧均未叠加字幕，已停止交付。请核对字幕时间。"))
            return
        }
        finishing = true
        writer.finishWriting { [self] in
            queue.async { [self] in completeFinishedWriter() }
        }
    }

    private func completeFinishedWriter() {
        dispatchPrecondition(condition: .onQueue(queue))
        guard let pending = continuation else { return }
        switch writer.status {
        case .completed:
            if cancelled { fail(CancellationError()); return }
            // Capture identity before the encoder exposes the handoff URL to its caller.
            do {
                let stamp = try MediaStamp(writer.outputURL)
                continuation = nil
                pending.resume(returning: (frames, stamp))
            } catch {
                fail(error)
            }
        case .failed:
            fail(writer.error ?? burnError("视频写入未完成"))
        case .cancelled:
            fail(CancellationError())
        default:
            break // No handoff or cleanup until the writer is terminal.
        }
    }

    private func fail(_ error: Error) {
        guard let pending = continuation else { return }
        continuation = nil
        if reader.status == .reading { reader.cancelReading() }
        if writer.status == .writing { writer.cancelWriting() }
        pending.resume(throwing: error)
    }
}
