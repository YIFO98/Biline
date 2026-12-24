import SwiftUI
import AppKit

/// Quiet circular `ⓘ` progressive-disclosure helper button.
/// Uses an explicit AppKit `NSPopover` sized to intrinsic text bounds so macOS SwiftUI
/// never stretches the popover vertically across the window height.
struct BilineInfoTip: View {
    let text: String
    var maxWidth: CGFloat = 256
    @State private var isPresented = false

    var body: some View {
        Button {
            isPresented.toggle()
        } label: {
            Image(systemName: "info.circle")
                .font(.system(size: 12, weight: .regular))
                .foregroundStyle(isPresented ? BilineTheme.warmGold : BilineTheme.textMuted)
                .frame(width: 18, height: 18)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .focusEffectDisabled()
        .help(text)
        .background(
            InfoTipPopoverAnchor(
                isPresented: $isPresented,
                text: text,
                width: maxWidth
            )
        )
    }
}

private struct InfoTipPopoverAnchor: NSViewRepresentable {
    @Binding var isPresented: Bool
    let text: String
    let width: CGFloat

    func makeCoordinator() -> Coordinator {
        Coordinator(isPresented: $isPresented)
    }

    func makeNSView(context: Context) -> NSView {
        let view = NSView(frame: .zero)
        view.wantsLayer = false
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        context.coordinator.isPresented = $isPresented
        if isPresented {
            if !context.coordinator.popover.isShown {
                context.coordinator.show(relativeTo: nsView, text: text, width: width)
            }
        } else if context.coordinator.popover.isShown {
            context.coordinator.popover.performClose(nil)
        }
    }

    @MainActor
    final class Coordinator: NSObject, NSPopoverDelegate {
        var isPresented: Binding<Bool>
        let popover: NSPopover

        init(isPresented: Binding<Bool>) {
            self.isPresented = isPresented
            self.popover = NSPopover()
            super.init()
            self.popover.behavior = .transient
            self.popover.animates = true
            self.popover.delegate = self
        }

        func show(relativeTo anchor: NSView, text: String, width: CGFloat) {
            let safeWidth = max(200, min(340, width))
            let content = Text(text)
                .font(.system(size: 13))
                .foregroundStyle(BilineTheme.paperWhite)
                .lineSpacing(3.5)
                .multilineTextAlignment(.leading)
                .fixedSize(horizontal: false, vertical: true)
                .frame(width: safeWidth - 28, alignment: .leading)
                .padding(.horizontal, 14)
                .padding(.vertical, 12)

            let host = NSHostingController(rootView: content)
            let fit = host.sizeThatFits(in: CGSize(width: safeWidth, height: 360))
            let height = max(42, min(280, ceil(fit.height)))
            host.preferredContentSize = NSSize(width: safeWidth, height: height)
            popover.contentViewController = host
            popover.contentSize = NSSize(width: safeWidth, height: height)
            popover.show(relativeTo: anchor.bounds, of: anchor, preferredEdge: .maxY)
        }

        func popoverDidClose(_ notification: Notification) {
            if isPresented.wrappedValue {
                isPresented.wrappedValue = false
            }
        }
    }
}
