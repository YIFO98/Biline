import Foundation
import CoreGraphics

/// Horizontal coordinates in the final, oriented video canvas. Positive always
/// means moving right, independent of the chosen anchor or language direction.
public struct SubtitlePlacement: Equatable, Sendable {
    public let alignment: SubtitleHorizontalAlignment
    public let width: CGFloat
    public let margin: CGFloat
    public let offset: CGFloat

    public init(canvas: CGSize, preset: SubtitleStylePreset) {
        alignment = preset.horizontalAlignment
        width = max(1, canvas.width)
        let ratio = preset.sideMarginRatio.isFinite ? min(0.5, max(0, preset.sideMarginRatio)) : 0
        margin = min((width - 1) / 2, width * CGFloat(ratio))
        offset = CGFloat(preset.horizontalOffsetAt1080p) * min(width, max(1,canvas.height)) / 1080
    }

    public var safeWidth: CGFloat { width - 2 * margin }

    public func origin(for lineWidth: CGFloat) -> CGFloat {
        switch alignment {
        case .leading: return margin + offset
        case .center: return (width - lineWidth) / 2 + offset
        case .trailing: return width - margin - lineWidth + offset
        }
    }

    /// A fixed anchor already outside the safe area cannot be repaired by
    /// shrinking the text. Do not offer that action in the width inspector.
    public var fittingWidth: CGFloat {
        switch alignment {
        case .leading: return offset < 0 ? 0 : max(0, safeWidth - offset)
        case .center: return max(0, safeWidth - 2 * abs(offset))
        case .trailing: return offset > 0 ? 0 : max(0, safeWidth + offset)
        }
    }

    public func layoutWidth(fit: Bool) -> CGFloat {
        fit && fittingWidth > 0 ? fittingWidth : safeWidth
    }

    /// Report each protrusion separately. Leave a tiny tolerance for cancellation
    /// at the exact right edge of a fractional-pixel canvas margin.
    func overflow(for lineWidth: CGFloat) -> (left: CGFloat, right: CGFloat) {
        let x = origin(for: lineWidth)
        let left = margin - x, right = x + lineWidth - (width - margin)
        return (left > 0.000_001 ? left : 0, right > 0.000_001 ? right : 0)
    }

    public var assAlignment: Int {
        switch alignment {
        case .leading: return 1
        case .center: return 2
        case .trailing: return 3
        }
    }

    /// ASS centers in the interval [L, W-R]. If one margin would be negative,
    /// add the same amount to both to preserve the center. Edge-aligned events
    /// use a position override only when the anchor itself is outside the canvas.
    public var assMargins: (left: Int, right: Int) {
        let base = Int(margin.rounded()), dx = Int(offset.rounded())
        let inset = alignment == .center ? max(base, abs(dx)) : base
        return (max(0, inset + dx), max(0, inset - dx))
    }

    func assOverride(height: Int, bottom: Int) -> String {
        let base = Int(margin.rounded()), dx = Int(offset.rounded())
        let x: Int
        switch alignment {
        case .leading where base + dx < 0: x = base + dx
        case .trailing where base - dx < 0: x = Int(width) - base + dx
        default: return ""
        }
        return "{\\pos(\(x),\(height - bottom))}"
    }
}
