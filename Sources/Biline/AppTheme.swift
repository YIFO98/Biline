import SwiftUI
import AppKit

// MARK: - Biline Adaptive Light & Dark Studio Design Tokens (Zero Pure Black / Pure White)

enum BilineTheme {
    private static func adaptive(light lightHex: String, dark darkHex: String) -> Color {
        Color(nsColor: NSColor(name: nil) { appearance in
            let isDark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            return NSColor.fromHex(isDark ? darkHex : lightHex)
        })
    }

    // Surfaces
    static let canvasBg = adaptive(light: "#F5F3EE", dark: "#16161A")
    static let panelBg = adaptive(light: "#FFFFFF", dark: "#1E1E24")
    static let cardBg = adaptive(light: "#F0EDE6", dark: "#23232B")
    static let cardElevated = adaptive(light: "#E8E4DB", dark: "#2A2A34")
    static let cardSelectedBg = adaptive(light: "#FDF6E7", dark: "#25221B")
    static let cardAlertBg = adaptive(light: "#FDF1F0", dark: "#261C1D")
    static let border = adaptive(light: "#DCD6CA", dark: "#32323D")
    static let borderSubtle = adaptive(light: "#E7E2D8", dark: "#282832")

    // Accents & Typography (High-contrast in both Light & Dark)
    static let warmGold = adaptive(light: "#A96A0B", dark: "#F6C95E")
    static let warmGoldDim = adaptive(light: "#C47D12", dark: "#D9A438")
    static let paperWhite = adaptive(light: "#1E1C19", dark: "#F4F2EC")
    static let textSecondary = adaptive(light: "#5E5951", dark: "#A8A39A")
    static let textMuted = adaptive(light: "#868076", dark: "#7E7A72")

    static let teal = adaptive(light: "#197A6E", dark: "#6AD4C3")
    static let green = adaptive(light: "#228648", dark: "#73D689")
    static let red = adaptive(light: "#C6423A", dark: "#F28C85")
    static let purple = adaptive(light: "#714CC7", dark: "#C4A8FC")

    // Video Stage (always cinema-neutral dark frame so subtitle colors stay 1:1 true-to-video)
    static let cinemaFrame = Color(hex: "#121216")
    static let cinemaHUD = Color(hex: "#141418")
    static let cinemaText = Color(hex: "#F4F2EC")
}

extension NSColor {
    static func fromHex(_ hex: String) -> NSColor {
        let clean = hex.trimmingCharacters(in: CharacterSet(charactersIn: "#"))
        var rgb: UInt64 = 0
        Scanner(string: clean).scanHexInt64(&rgb)
        let r = CGFloat((rgb >> 16) & 0xFF) / 255.0
        let g = CGFloat((rgb >> 8) & 0xFF) / 255.0
        let b = CGFloat(rgb & 0xFF) / 255.0
        return NSColor(srgbRed: r, green: g, blue: b, alpha: 1.0)
    }
}

extension Color {
    init(hex: String) {
        let clean = hex.trimmingCharacters(in: CharacterSet(charactersIn: "#"))
        var rgb: UInt64 = 0
        Scanner(string: clean).scanHexInt64(&rgb)
        let r = Double((rgb >> 16) & 0xFF) / 255.0
        let g = Double((rgb >> 8) & 0xFF) / 255.0
        let b = Double(rgb & 0xFF) / 255.0
        self.init(.sRGB, red: r, green: g, blue: b, opacity: 1.0)
    }

    func toHexString() -> String {
        let ns = NSColor(self).usingColorSpace(.sRGB) ?? NSColor(srgbRed: 0.96, green: 0.79, blue: 0.37, alpha: 1)
        let r = Int((ns.redComponent * 255.0).rounded())
        let g = Int((ns.greenComponent * 255.0).rounded())
        let b = Int((ns.blueComponent * 255.0).rounded())
        return String(format: "#%02X%02X%02X", r, g, b)
    }
}

struct PillBadge: View {
    let text: String
    var color: Color = BilineTheme.warmGold

    var body: some View {
        Text(text)
            .font(.system(size: 10.5, weight: .medium))
            .foregroundColor(color)
            .padding(.horizontal, 7)
            .padding(.vertical, 2.5)
            .background(color.opacity(0.13))
            .overlay(Capsule().stroke(color.opacity(0.28), lineWidth: 1))
            .clipShape(Capsule())
    }
}
