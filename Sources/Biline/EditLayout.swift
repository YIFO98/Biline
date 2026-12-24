import SwiftUI
import AppKit

enum StyleInspectorTab: String, CaseIterable, Identifiable {
    case chinese = "上轨主字幕"
    case original = "下轨副字幕"
    case layout = "版面安全"
    var id: String { rawValue }
}

/// Layout is local to the window, never part of a project or its save revision.
struct EditLayout: Equatable {
    static let inspectorWidth: CGFloat = 300
    static let horizontalGrip: CGFloat = 8
    static let verticalGrip: CGFloat = 6
    static let defaultFraction: CGFloat = 0.66
    static let defaultIndex: CGFloat = 340
    var indexVisible = true
    private(set) var indexWidth = Self.defaultIndex
    private(set) var fraction = Self.defaultFraction

    static func snappedOffset(_ value: Double) -> Double {
        guard value.isFinite else { return 0 }
        return min(300, max(-300, (value / 2).rounded() * 2))
    }

    mutating func resizeStage(to proposed: CGFloat) {
        guard proposed.isFinite else { return }
        fraction = min(0.78, max(0.45, proposed))
    }

    mutating func resizeIndex(to proposed: CGFloat) {
        guard proposed.isFinite else { return }
        indexWidth = min(440, max(280, proposed))
    }

    func dimensions(in size: CGSize, inspector: Bool) -> (viewer: CGFloat, upper: CGFloat, lower: CGFloat) {
        let side = indexVisible ? indexWidth + Self.verticalGrip : 0
        let right = inspector ? Self.inspectorWidth : 0
        let height = max(0, size.height - Self.horizontalGrip)
        let upper = (height * fraction).rounded()
        return (max(0, size.width - side - right), upper, height - upper)
    }
}

struct EditDivider: View {
    let vertical: Bool
    let value: CGFloat
    let reset: CGFloat
    let update: (CGFloat) -> Void
    @State private var origin: CGFloat?
    @State private var hovering = false

    var body: some View {
        let active = hovering || origin != nil
        ZStack {
            BilineTheme.cardBg
            Capsule()
                .fill(active ? BilineTheme.warmGold : BilineTheme.textMuted.opacity(0.5))
                .frame(width: vertical ? 2 : 46, height: vertical ? 40 : 2.5)
        }
        .frame(width: vertical ? EditLayout.verticalGrip : nil,
               height: vertical ? nil : EditLayout.horizontalGrip)
        .contentShape(Rectangle())
        .onHover { over in
            hovering = over
            if over { (vertical ? NSCursor.resizeLeftRight : NSCursor.resizeUpDown).set() }
            else { NSCursor.arrow.set() }
        }
        .gesture(DragGesture(minimumDistance: 1, coordinateSpace: .global)
            .onChanged { drag in
                if origin == nil { origin = value }
                let delta = vertical ? drag.translation.width : drag.translation.height
                update((origin ?? value) + delta)
            }
            .onEnded { _ in origin = nil })
        .onTapGesture(count: 2) { update(reset) }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(vertical ? "字幕索引宽度" : "监视器与时间轴高度")
        .accessibilityValue("\(Int(value.rounded())) 点")
        .accessibilityAdjustableAction { direction in update(value + (direction == .increment ? 12 : -12)) }
        .help(vertical ? "拖动调整字幕索引宽度，双击恢复 340 pt" : "上下拖动调整画面和时间轴，双击恢复 66% / 34%")
    }
}
