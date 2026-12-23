import Foundation

/// Screen distances are in points. Never round a long timeline to at least one point per second.
public enum TimelineMath {
    public static func fitScale(width: CGFloat, duration: Double) -> CGFloat {
        max(1, width - 16) / CGFloat(max(1, duration))
    }

    public static func zoomStart(start: Double, scale: CGFloat, newScale: CGFloat, anchor: CGFloat,
                                 width: CGFloat, duration: Double) -> Double {
        guard scale > 0, newScale > 0 else { return 0 }
        let x = min(width, max(0, anchor))
        let current = max(0, min(start, duration - Double(width / scale)))
        let time = current + Double(x / scale)
        return max(0, min(time - Double(x / newScale), duration - Double(width / newScale)))
    }

    public static func steppedTime(ms: Int, frames: Int, fps: Double, durationMs: Int) -> Int {
        let rate = fps.isFinite && fps > 0 ? fps : 24
        let frame = (Double(ms) * rate / 1000).rounded() + Double(frames)
        let time = min(Double(durationMs), max(0, frame * 1000 / rate))
        return Int(time.rounded())
    }
}
