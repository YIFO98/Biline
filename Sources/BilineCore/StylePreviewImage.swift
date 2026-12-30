import Foundation
import CoreGraphics

/// Only the band containing the subtitle is allocated. Its rectangle uses
/// top-left video coordinates, while the burn renderer draws bottom-up.
public struct StylePreviewImage: Sendable {
    public let image: CGImage
    public let canvas: CGSize
    public let band: CGRect
    public let tracks: [TrackWidth]
    public let centerX: CGFloat
    public let centerY: CGFloat
    public let rasterScale: CGFloat

    public var overflows: Bool { tracks.contains(where: \.overflows) }
    public var wasReduced: Bool { tracks.contains { $0.sizeRatio < 0.9999 } }

    public static func render(_ cue: SubtitleCue, input: WidthInputs) -> Self? {
        let tracks = input.measure(cue)
        let canvas = input.canvas
        let preset = input.preset
        let scale = min(canvas.width, canvas.height) / 1080
        guard !tracks.isEmpty, canvas.width <= 65_536, canvas.height <= 65_536 else { return nil }

        let effectiveBottomAt1080p = max(12.0, min(720.0, preset.bottomMarginAt1080p + (cue.verticalOffsetAt1080p ?? 0.0)))
        let bottom: CGFloat = CGFloat(effectiveBottomAt1080p) * scale
        let lineGap: CGFloat = tracks.count > 1 ? CGFloat(preset.lineSpacing) * scale : 0
        let textHeight: CGFloat = tracks.reduce(lineGap) { $0 + $1.lineHeight }
        let topPad: CGFloat = CGFloat(2 * preset.chineseTop.outlineWidth + 5 * preset.chineseTop.shadowDepth + 12)
        let bottomPad: CGFloat = CGFloat(2 * preset.originalBottom.outlineWidth + 5 * preset.originalBottom.shadowDepth + 12)
        let bleed: CGFloat = max(CGFloat(10), max(topPad, bottomPad)) * scale + 6
        // Preserve the burner's origin. Translating the context even by an
        // integer can change antialiasing at the edges of a CoreText stroke.
        let height: CGFloat = min(canvas.height, ceil(bottom + textHeight + bleed))
        guard height.isFinite, height > 0 else { return nil }

        // Keep full resolution for normal sources. Bound allocations even for
        // unusually large media. Display and font metrics stay in output pixels.
        let areaFactor: CGFloat = sqrt(6_000_000 / (canvas.width * height))
        let factor: CGFloat = min(1, 8192 / canvas.width, 4096 / height, areaFactor)
        let w = max(1, Int((canvas.width * factor).rounded()))
        let h = max(1, Int((height * factor).rounded()))
        let color = CGColorSpace(name: CGColorSpace.itur_709) ?? CGColorSpaceCreateDeviceRGB()
        let flags = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue
        guard let context = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8,
                                      bytesPerRow: w * 4, space: color, bitmapInfo: flags) else { return nil }
        context.clear(CGRect(x: 0, y: 0, width: w, height: h))
        context.scaleBy(x: CGFloat(w) / canvas.width, y: CGFloat(h) / height)
        SubtitleFrameRenderer.drawCue(cue, in: context, canvasSize: canvas, preset: preset, mode: input.mode)
        guard let image = context.makeImage() else { return nil }
        let band = CGRect(x: 0, y: canvas.height - height, width: canvas.width, height: height)
        return Self(image: image, canvas: canvas, band: band, tracks: tracks,
                    centerX: TrackWidth.envelope(tracks, in: canvas).midX,
                    centerY: canvas.height - bottom - textHeight / 2, rasterScale: factor)
    }
}
