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
    }

    public var canvas: CGSize { CGSize(width:width,height:height) }
    public var placement: SubtitlePlacement { SubtitlePlacement(canvas: canvas, preset: preset) }
    public var safeWidth: CGFloat { placement.safeWidth }

    public func measure(_ cue: SubtitleCue, fit: Bool = false) -> [TrackWidth] {
        var measurements = [TrackWidth]()
        let scale = CGFloat(min(width,height)) / 1080
        let position = placement
        func inspect(_ raw: String, _ style: TrackStyle, _ isChinese: Bool) {
            let text = SubtitleCodec.formatDisplayText(raw, punctuation: preset.punctuationStyle)
            guard style.enabled, !text.isEmpty else { return }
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
        let topText = (mode == .bilingual && preset.swapTrackOrder) ? cue.sourceText : cue.targetText
        let bottomText = (mode == .bilingual && preset.swapTrackOrder) ? cue.targetText : cue.sourceText
        if mode != .sourceOnly { inspect(topText, preset.chineseTop, true) }
        if mode != .chineseOnly { inspect(bottomText, preset.originalBottom, false) }
        return measurements
    }

    /// The original cue and the rest of the project remain immutable. Both
    /// halves must preserve the original language content and outer timestamps.
    func proposedSplit(_ cue: SubtitleCue) -> [SubtitleCue]? {
        guard !cue.isLocked, cue.durationMs >= 1_540 else { return nil }
        let parts = SegmentationAndQC.splitCue(cue)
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
        return preserved(\.sourceText) && preserved(\.targetText) ? parts : nil
    }

    public func scan() async throws -> WidthAudit {
        var entries = [WidthEntry]()
        var checkedTracks = 0
        for cue in cues {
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

    /// Keep the actual text center, not the video center, in the loupe.
    /// Crop is returned in image pixels so safety guides can use the same transform.
    public func subtitleCrop(for input: WidthInputs) -> CGRect {
        let preset = input.preset
        let scale = min(input.canvas.width,input.canvas.height) / 1080
        let lower = CGFloat(preset.bottomMarginAt1080p) * scale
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
        return WidthPreview(image:final,usedSource:image != nil,timeMs:mid,actualTimeMs:sampled,textBounds:textBounds)
    }
}
