import AppKit
import SwiftUI

/// One set of non-editor hit regions for each workspace. The monitor returns
/// the original mouse event so that the first click also scrubs or plays.
@MainActor
final class StudioFocus {
    enum KeyRoute: Equatable { case editor, consumed, shortcuts }
    private let regions = NSHashTable<NSView>.weakObjects()
    var onEscapeExit: (() -> Void)?

    func register(_ view: NSView) { regions.add(view) }
    func unregister(_ view: NSView) { regions.remove(view) }

    static func editing(_ responder: NSResponder?) -> Bool {
        responder is NSTextInputClient || responder is NSText || responder is NSTextField
    }

    @discardableResult
    func resign(in window: NSWindow) -> Bool {
        guard window.attachedSheet == nil, Self.editing(window.firstResponder) else { return false }
        return window.makeFirstResponder(nil)
    }

    func click(in window: NSWindow, at point: CGPoint, cinema: Bool = false) {
        guard Self.editing(window.firstResponder), window.attachedSheet == nil else { return }
        for view in regions.allObjects where view.window === window && !view.isHiddenOrHasHiddenAncestor {
            guard ((view as? StudioFocusRegion.Region)?.cinema ?? false) == cinema else { continue }
            // For unclipped AppKit views visibleRect may span the whole window.
            if view.bounds.intersection(view.visibleRect).contains(view.convert(point, from: nil)) {
                resign(in: window)
                return
            }
        }
    }

    /// A composition's Return/Escape belongs to the input method. A second
    /// unmodified press after composition exits the field, never the whole view.
    func route(in window: NSWindow, key: UInt16, modifiers: NSEvent.ModifierFlags,
               repeating: Bool) -> KeyRoute {
        let responder = window.firstResponder
        guard window.attachedSheet == nil else { return .editor }
        guard Self.editing(responder) else { return .shortcuts }
        guard [36, 76, 53].contains(key), !repeating,
              modifiers.intersection([.command, .control, .option, .shift]).isEmpty,
              (responder as? NSTextInputClient)?.hasMarkedText() != true else { return .editor }
        if key == 53 {
            onEscapeExit?()
        }
        return resign(in: window) ? .consumed : .editor
    }
}

struct StudioFocusRegion: NSViewRepresentable {
    let focus: StudioFocus
    var cinema = false

    final class Region: NSView {
        weak var owner: StudioFocus?
        var cinema = false
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }

    func makeNSView(context: Context) -> Region {
        let view = Region()
        view.cinema = cinema
        view.owner = focus
        focus.register(view)
        return view
    }

    func updateNSView(_ view: Region, context: Context) {
        view.cinema = cinema
        if view.owner !== focus {
            view.owner?.unregister(view)
            view.owner = focus
            focus.register(view)
        }
    }

    static func dismantleNSView(_ view: Region, coordinator: ()) {
        view.owner?.unregister(view)
        view.owner = nil
    }
}
