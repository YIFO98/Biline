import CryptoKit
import Foundation
import AVFoundation
import CoreGraphics

public struct WidthInputs: Equatable, Sendable {
    public let projectID: UUID
    public let cues: [SubtitleCue]
    public let preset: SubtitleStylePreset
    public let mode: SubtitleExportMode
    public let width: Int
    public let height: Int
    public let source: URL?
    public let sourceStamp: MediaStamp?
    public let burnsVideo: Bool
    private let media: MediaInspection?
    private let durationSeconds: Double?
    private let fps: Double

    public init(project: BilineProject, cues: [SubtitleCue], mode: SubtitleExportMode,
                media: MediaInspection? = nil, burnsVideo: Bool = true) {
        projectID = project.id
        self.cues = cues
        self.mode = mode
        preset = project.customStyle
        width = max(2,(media?.width ?? project.width) & ~1)
        height = max(2,(media?.height ?? project.height) & ~1)
        source = project.videoPath.map { URL(fileURLWithPath:$0) }
        sourceStamp = media?.stamp
        self.burnsVideo = burnsVideo
        self.media = media
        durationSeconds = project.durationSeconds > 0 ? project.durationSeconds : nil
        fps = project.fps
    }

    public var canvas: CGSize { CGSize(width:width,height:height) }
    public var placement: SubtitlePlacement { SubtitlePlacement(canvas: canvas, preset: preset) }
    public var safeWidth: CGFloat { placement.safeWidth }

    public func displayedLines(_ cue: SubtitleCue) -> ResolvedCueTracks {
        SubtitleCodec.resolveVisibleTracks(for: cue, preset: preset, mode: mode)
    }

    public func projectTrackName(for track: TrackWidth) -> String {
        // TrackWidth.isChinese is the physical top style, including when it carries the source.
        let source = mode == .bilingual ? track.isChinese == preset.swapTrackOrder : mode == .sourceOnly
        return TaskLifecycleGuards.projectTrackName(source: source, swapped: preset.swapTrackOrder)
    }

    public func measure(_ cue: SubtitleCue, fit: Bool = false) -> [TrackWidth] {
        var measurements = [TrackWidth]()
        let scale = CGFloat(min(width,height)) / 1080
        let position = placement
        func inspect(_ text: String, _ style: TrackStyle, _ isChinese: Bool) {
            let layout = SubtitleFrameRenderer.lineLayout(text,style:style,scale:scale,maxWidth:position.layoutWidth(fit: fit),fit:fit)
            let outline = max(0,CGFloat(style.outlineWidth)) * 2 * scale
            let natural = position.overflow(for: layout.naturalWidth + outline)
            let rendered = position.overflow(for: layout.width + outline)
            measurements.append(TrackWidth(
                isChinese: isChinese, original: layout.naturalWidth + outline, rendered: layout.width + outline,
                available: position.safeWidth, sizeRatio: layout.fontSize / layout.baseSize,
                fontSize: layout.fontSize, lineHeight: layout.height,
                originX: position.origin(for: layout.width), contentWidth: layout.width,
                initiallyWide: natural.left > 0 || natural.right > 0,
                leftOverflow: rendered.left, rightOverflow: rendered.right
            ))
        }
        let lines = displayedLines(cue)
        if lines.hasTop { inspect(lines.topText, preset.chineseTop, true) }
        if lines.hasBottom { inspect(lines.bottomText, preset.originalBottom, false) }
        return measurements
    }

    /// The original cue and the rest of the project remain immutable. Both
    /// halves must preserve the original language content and outer timestamps.
    func proposedSplit(_ cue: SubtitleCue) -> [SubtitleCue]? {
        Self.splitParts(of: cue)
    }

    /// Match the actual part from the current manuscript. Parent ID and ordinal
    /// alone would let a stale preview reposition an unrelated replacement.
    public static func isCurrentPreviewPart(_ part: SubtitleCue, of parent: SubtitleCue) -> Bool {
        guard let ordinal = part.splitPartIndex, let parts = splitParts(of: parent),
              parts.indices.contains(ordinal) else { return false }
        let current = parts[ordinal]
        return current.id == part.id && part.originCueIds == current.originCueIds
            && current.startMs == part.startMs && current.endMs == part.endMs
            && current.sourceText == part.sourceText && current.targetText == part.targetText
    }

    private static func splitParts(of cue: SubtitleCue) -> [SubtitleCue]? {
        guard !cue.isLocked, cue.durationMs >= 1_540 else { return nil }
        var parts = SegmentationAndQC.splitCue(cue)
        guard parts.count == 2, parts[0].startMs == cue.startMs, parts[1].endMs == cue.endMs,
              parts[0].endMs <= parts[1].startMs,
              parts.allSatisfy({ $0.durationMs >= 750 }) else { return nil }
        func preserved(_ path: KeyPath<SubtitleCue,String>) -> Bool {
            let text = cue[keyPath:path].trimmingCharacters(in:.whitespacesAndNewlines)
            let values = parts.map { $0[keyPath:path] }
            if text.isEmpty { return values.allSatisfy(\.isEmpty) }
            guard values.allSatisfy({ !$0.isEmpty }) else { return false }
            return text == values.joined() || text == values.joined(separator:" ")
        }
        guard preserved(\.sourceText) && preserved(\.targetText) else { return nil }
        let parentLineage = cue.lineageCueIds
        for idx in parts.indices {
            // Bind even an unchanged half to this version of the entire parent. Index,
            // styling and vertical positions deliberately do not affect selection.
            let seed = "biline-split-v1|\(cue.id.uuidString)|\(idx)|\(parts[idx].startMs)|\(parts[idx].endMs)|\(parts[idx].sourceText)|\(parts[idx].targetText)"
                + "|\(cue.startMs)|\(cue.endMs)|\(cue.sourceText.utf8.count)|\(cue.sourceText)|\(cue.targetText)"
            var bytes = Array(SHA256.hash(data: Data(seed.utf8)).prefix(16))
            bytes[6] = (bytes[6] & 0x0F) | 0x50
            bytes[8] = (bytes[8] & 0x3F) | 0x80
            let stableId = UUID(uuid: (
                bytes[0], bytes[1], bytes[2], bytes[3],
                bytes[4], bytes[5], bytes[6], bytes[7],
                bytes[8], bytes[9], bytes[10], bytes[11],
                bytes[12], bytes[13], bytes[14], bytes[15]
            ))
            parts[idx].id = stableId
            parts[idx].originCueIds = parentLineage
            parts[idx].splitPartIndex = idx
            if let overrideOffset = cue.splitPartOffsetsAt1080p?[idx] {
                parts[idx].verticalOffsetAt1080p = overrideOffset
            }
        }
        return parts
    }

    public func scan() async throws -> WidthAudit {
        var entries = [WidthEntry]()
        var checkedTracks = 0
        // Do not warn about overflows that cannot appear in the video. Keep
        // input.cues intact so selected splits are still applied to the manuscript.
        let measured: [SubtitleCue]
        if burnsVideo && (durationSeconds != nil || media != nil) {
            measured = TaskLifecycleGuards.resolveDelivery(
                cues: cues, preset: preset, mode: mode, includesVideo: true, includeASS: false,
                mediaDurationSeconds: durationSeconds, mediaFPS: fps, media: media
            ).cues
        } else {
            measured = cues
        }
        for cue in measured {
            try Task.checkCancellation()
            let tracks = autoreleasepool { measure(cue) }
            checkedTracks += tracks.count
            guard tracks.contains(where: \.initiallyWide) else { continue }
            let fit = burnsVideo && !cue.isLocked && placement.fittingWidth > 0 ? measure(cue,fit:true) : []
            let split = proposedSplit(cue) ?? []
            entries.append(WidthEntry(cue:cue, tracks:tracks, fitted:fit, split:split,
                                      splitTracks:split.map { measure($0) }))
        }
        return WidthAudit(input:self, checkedTracks:checkedTracks, entries:entries)
    }
}

public struct TrackWidth: Equatable, Sendable {
    public let isChinese: Bool
    public let original: CGFloat
    public let rendered: CGFloat
    public let available: CGFloat
    public let sizeRatio: CGFloat
    public let fontSize: CGFloat
    public let lineHeight: CGFloat
    public let originX: CGFloat
    public let contentWidth: CGFloat
    public let initiallyWide: Bool
    public let leftOverflow: CGFloat
    public let rightOverflow: CGFloat
    public var overflows: Bool { leftOverflow > 0 || rightOverflow > 0 }

    static func envelope(_ tracks: [TrackWidth], in canvas: CGSize) -> CGRect {
        let low = tracks.map(\.originX).min() ?? canvas.width/2
        let high = tracks.map { $0.originX + $0.contentWidth }.max() ?? canvas.width/2
        return CGRect(x: low, y: 0, width: max(0,high-low), height: canvas.height)
    }
}

public enum WidthChoice: String, CaseIterable, Sendable {
    case original = "当前排版"
    case fit = "单句缩小"
    case split = "拆成两句"
}

public struct WidthEntry: Identifiable, Sendable {
    public var id: UUID { cue.id }
    public let cue: SubtitleCue
    public let tracks: [TrackWidth]
    public let fitted: [TrackWidth]
    public let split: [SubtitleCue]
    public let splitTracks: [[TrackWidth]]
    public var canFit: Bool {
        !fitted.isEmpty && fitted != tracks && !fitted.contains(where:\.overflows)
    }
    public var canSplit: Bool { split.count == 2 && !splitTracks.joined().contains(where:\.overflows) }
    public var overflow: Bool { tracks.contains(where:\.overflows) }
    public func mayApply(_ choice: WidthChoice) -> Bool {
        switch choice {
        case .original: return true
        case .fit: return canFit
        case .split: return canSplit
        }
    }
}

public struct WidthAudit: Sendable {
    public let input: WidthInputs
    public let checkedTracks: Int
    public let entries: [WidthEntry]
    public var overflowCount: Int { entries.filter(\.overflow).count }

    public func delivery(choices: [UUID:WidthChoice]) -> WidthDelivery {
        let byID = Dictionary(entries.map { ($0.id,$0) }, uniquingKeysWith: { first,_ in first })
        var output = [SubtitleCue]()
        var fitIDs = Set<UUID>()
        var splitCount = 0
        var remaining = 0
        for cue in input.cues {
            guard let entry = byID[cue.id], let selected = choices[cue.id],
                  entry.mayApply(selected), selected != .original else {
                output.append(cue)
                if byID[cue.id]?.overflow == true { remaining += 1 }
                continue
            }
            if selected == .fit {
                fitIDs.insert(cue.id)
                output.append(cue)
            } else {
                splitCount += 1
                output.append(contentsOf:entry.split)
            }
        }
        if splitCount > 0 {
            for i in output.indices { output[i].index = i+1 }
        }
        return WidthDelivery(cues:output,fitIDs:fitIDs,splitCount:splitCount,remaining:remaining)
    }
}

public struct WidthDelivery: Sendable {
    public let cues: [SubtitleCue]
    public let fitIDs: Set<UUID>
    public let splitCount: Int
    public let remaining: Int
}

public struct WidthPreview: Sendable {
    public let image: CGImage
    public let usedSource: Bool
    public let timeMs: Int
    public let actualTimeMs: Int?

    public let textBounds: CGRect
    public let effectiveBottomMarginAt1080p: Double
    public let sourceGraphicOcclusionScore: Double
    public let suggestedSafeVerticalOffsetAt1080p: Double?

    public var hasSourceGraphicOcclusionRisk: Bool {
        usedSource && sourceGraphicOcclusionScore >= 0.058
    }

    /// Keep the actual text center, not the video center, in the loupe.
    /// Crop is returned in image pixels so safety guides can use the same transform.
    public func subtitleCrop(for input: WidthInputs) -> CGRect {
        let preset = input.preset
        let scale = min(input.canvas.width,input.canvas.height) / 1080
        let lower = CGFloat(effectiveBottomMarginAt1080p) * scale
        let typeHeight = CGFloat(preset.chineseTop.fontSizeAt1080p + preset.originalBottom.fontSizeAt1080p)
        let span = max(52, (typeHeight + CGFloat(preset.lineSpacing)) * scale * 1.5)
        let ix = CGFloat(image.width), iy = CGFloat(image.height)
        let sx = ix / input.canvas.width, sy = iy / input.canvas.height
        let height = min(iy, max(ix * 0.24, span * 1.9 * sy))
        let width = min(ix, max(ix * 0.42, textBounds.width * sx + 64 * scale * sx))
        let x = min(ix - width, max(0, textBounds.midX * sx - width/2))
        let y = min(iy - height, max(0, iy - (lower + span/2) * sy - height/2))
        let full = CGRect(x:0,y:0,width:ix,height:iy)
        return CGRect(x:x,y:y,width:width,height:height).integral.intersection(full)
    }

    public func subtitleRegion(for input: WidthInputs) -> CGImage {
        image.cropping(to: subtitleCrop(for:input)) ?? image
    }

    public func guideFractions(for input: WidthInputs, magnified: Bool) -> [CGFloat] {
        let width = CGFloat(image.width)
        let crop = magnified ? subtitleCrop(for:input) : CGRect(x:0,y:0,width:width,height:CGFloat(image.height))
        let edge = input.placement.margin * width / input.canvas.width
        return [edge, width-edge].map { ($0-crop.minX)/crop.width }.filter { (0...1).contains($0) }
    }

    /// Draw at delivery coordinates, downsampling only the preview canvas. No
    /// player, sound, project write or remote operation is involved.
    public static func render(cue: SubtitleCue, input: WidthInputs, fit: Bool = false) async throws -> WidthPreview {
        try Task.checkCancellation()
        let mid = cue.startMs + (cue.endMs - cue.startMs) / 2
        let factor = min(1, 1_600 / max(input.canvas.width,input.canvas.height))
        let width = max(1, Int((input.canvas.width*factor).rounded()))
        let height = max(1, Int((input.canvas.height*factor).rounded()))
        var image: CGImage?
        var sampled: Int?
        if let url = input.source, url.isFileURL, FileManager.default.fileExists(atPath:url.path) {
            let generator = AVAssetImageGenerator(asset: AVURLAsset(url:url))
            generator.appliesPreferredTrackTransform = true
            generator.maximumSize = CGSize(width:width,height:height)
            generator.requestedTimeToleranceBefore = .zero
            generator.requestedTimeToleranceAfter = .zero
            if let frame = try? await generator.image(at:CMTime(value:CMTimeValue(mid),timescale:1000)) {
                image = frame.image
                if frame.actualTime.isNumeric { sampled = Int((frame.actualTime.seconds*1000).rounded()) }
            }
        }
        try Task.checkCancellation()
        let color = CGColorSpace(name:CGColorSpace.itur_709) ?? CGColorSpaceCreateDeviceRGB()
        let info = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue
        guard let ctx = CGContext(data:nil,width:width,height:height,bitsPerComponent:8,
                                  bytesPerRow:width*4,space:color,bitmapInfo:info) else {
            throw CocoaError(.fileReadUnknown)
        }
        ctx.scaleBy(x:CGFloat(width)/input.canvas.width,y:CGFloat(height)/input.canvas.height)
        let bounds = CGRect(origin:.zero,size:input.canvas)
        if let image { ctx.draw(image,in:bounds) }
        else {
            ctx.setFillColor(SubtitleFrameRenderer.cgColor(fromHex:"#242529"))
            ctx.fill(bounds)
        }
        SubtitleFrameRenderer.drawCue(cue,in:ctx,canvasSize:input.canvas,preset:input.preset,
                                      mode:input.mode,fitToSafeWidth:fit)
        guard let final = ctx.makeImage() else { throw CocoaError(.fileReadUnknown) }
        let textBounds = TrackWidth.envelope(input.measure(cue, fit: fit), in: input.canvas)
        let effBottom1080 = max(12.0, min(720.0, input.preset.bottomMarginAt1080p + (cue.verticalOffsetAt1080p ?? 0.0)))
        var occlusionScore = 0.0
        var suggestedOffset: Double? = nil
        if let rawSourceImage = image {
            let measured = Self.analyzeSourceGraphicOcclusion(
                sourceImage: rawSourceImage,
                cue: cue,
                input: input,
                textBounds: textBounds,
                currentBottomAt1080p: effBottom1080,
                fit: fit
            )
            occlusionScore = measured.score
            suggestedOffset = measured.suggestedOffsetAt1080p
        }
        return WidthPreview(
            image: final,
            usedSource: image != nil,
            timeMs: mid,
            actualTimeMs: sampled,
            textBounds: textBounds,
            effectiveBottomMarginAt1080p: effBottom1080,
            sourceGraphicOcclusionScore: occlusionScore,
            suggestedSafeVerticalOffsetAt1080p: suggestedOffset
        )
    }

    /// Inspects the clean un-overlaid source video frame inside the exact subtitle footprint for sharp high-contrast
    /// burned-in graphics / titles (such as `CHECK OUT / THIS VIDEO` end cards) and proposes a collision-free vertical offset.
    private static func analyzeSourceGraphicOcclusion(
        sourceImage: CGImage,
        cue: SubtitleCue,
        input: WidthInputs,
        textBounds: CGRect,
        currentBottomAt1080p: Double,
        fit: Bool
    ) -> (score: Double, suggestedOffsetAt1080p: Double?) {
        let tracks = input.measure(cue, fit: fit)
        guard !tracks.isEmpty, textBounds.width > 8 else { return (0, nil) }
        let sw = 320
        let sh = max(90, Int((Double(sw) * Double(input.canvas.height) / max(1.0, Double(input.canvas.width))).rounded()))
        var pixels = [UInt8](repeating: 0, count: sw * sh * 4)
        let cs = CGColorSpaceCreateDeviceRGB()
        let bmp = CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue
        let drawn = pixels.withUnsafeMutableBytes { buf -> Bool in
            guard let ptr = buf.baseAddress,
                  let ctx = CGContext(data: ptr, width: sw, height: sh, bitsPerComponent: 8, bytesPerRow: sw * 4, space: cs, bitmapInfo: bmp) else {
                return false
            }
            ctx.draw(sourceImage, in: CGRect(x: 0, y: 0, width: sw, height: sh))
            return true
        }
        guard drawn else { return (0, nil) }

        let scale1080 = min(Double(input.canvas.width), Double(input.canvas.height)) / 1080.0
        let gapCanvas = tracks.count > 1 ? Double(input.preset.lineSpacing) * scale1080 : 0.0
        let blockHeightCanvas = tracks.reduce(gapCanvas) { $0 + Double($1.lineHeight) } + 10.0 * scale1080
        let sx = Double(sw) / max(1.0, Double(input.canvas.width))
        let sy = Double(sh) / max(1.0, Double(input.canvas.height))
        let x0 = max(1, min(sw - 3, Int((Double(textBounds.minX) * sx).rounded(.down))))
        let x1 = max(x0 + 2, min(sw - 2, Int((Double(textBounds.maxX) * sx).rounded(.up))))

        func bandScore(bottomAt1080p: Double) -> Double {
            let bottomCanvas = bottomAt1080p * scale1080
            let topFromTopCanvas = Double(input.canvas.height) - (bottomCanvas + blockHeightCanvas)
            let botFromTopCanvas = Double(input.canvas.height) - max(0.0, bottomCanvas - 4.0 * scale1080)
            let y0 = max(1, min(sh - 3, Int((topFromTopCanvas * sy).rounded(.down))))
            let y1 = max(y0 + 2, min(sh - 2, Int((botFromTopCanvas * sy).rounded(.up))))
            var highContrastEdges = 0
            var totalSamples = 0
            for y in y0..<y1 {
                for x in x0..<x1 {
                    let idx = (y * sw + x) * 4
                    let r = Int(pixels[idx]), g = Int(pixels[idx + 1]), b = Int(pixels[idx + 2])
                    let lum = (299 * r + 587 * g + 114 * b) / 1000
                    let rRight = Int(pixels[idx + 4]), gRight = Int(pixels[idx + 5]), bRight = Int(pixels[idx + 6])
                    let lumRight = (299 * rRight + 587 * gRight + 114 * bRight) / 1000
                    let idxDown = ((y + 1) * sw + x) * 4
                    let lumDown = (299 * Int(pixels[idxDown]) + 587 * Int(pixels[idxDown + 1]) + 114 * Int(pixels[idxDown + 2])) / 1000
                    let maxL = max(lum, max(lumRight, lumDown))
                    let minL = min(lum, min(lumRight, lumDown))
                    let grad = max(abs(lum - lumRight), abs(lum - lumDown))
                    if maxL >= 182 && (maxL - minL) >= 58 && grad >= 48 {
                        highContrastEdges += 1
                    }
                    totalSamples += 1
                }
            }
            guard totalSamples > 0 else { return 0 }
            return Double(highContrastEdges) / Double(totalSamples)
        }

        let currentScore = bandScore(bottomAt1080p: currentBottomAt1080p)
        guard currentScore >= 0.058 else { return (currentScore, nil) }

        let candidates1080: [Double] = [18.0, 48.0, 316.0, 368.0, 108.0, 168.0, 236.0]
        var bestMargin: Double? = nil
        var bestScore = currentScore
        for cand in candidates1080 where abs(cand - currentBottomAt1080p) >= 18.0 {
            let s = bandScore(bottomAt1080p: cand)
            // Slightly prefer lower gentle moves (like 18px snug bottom) when equally clean (< 0.020)
            let tieAdjusted = s + (cand > 250 ? 0.004 : 0.0)
            if s < currentScore * 0.45 && tieAdjusted < bestScore {
                bestScore = tieAdjusted
                bestMargin = cand
            }
        }
        let suggested = bestMargin.map { $0 - input.preset.bottomMarginAt1080p }
        return (currentScore, suggested)
    }
}
