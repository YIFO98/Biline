import SwiftUI
import AppKit

// MARK: - Analytical Spring & Droplet Stretch Physics (Adapted from Lyris / bilalgursen/liquid-glass, MIT)

struct BilineLensSpring: Equatable, Sendable {
    var position: Double
    var velocity: Double

    init(position: Double = 0, velocity: Double = 0) {
        self.position = position
        self.velocity = velocity
    }

    @discardableResult
    mutating func step(target: Double, omega: Double, zeta: Double, dt: Double) -> Bool {
        let clampedDT = min(max(dt, 0), 0.05)
        let d = position - target
        if zeta > 0.9995 {
            let b = velocity + omega * d
            let e = exp(-omega * clampedDT)
            position = target + (d + b * clampedDT) * e
            velocity = (velocity - omega * b * clampedDT) * e
        } else {
            let wd = omega * sqrt(max(0, 1.0 - zeta * zeta))
            let b = (velocity + zeta * omega * d) / wd
            let e = exp(-zeta * omega * clampedDT)
            let c = cos(wd * clampedDT)
            let s = sin(wd * clampedDT)
            let x = (d * c + b * s) * e
            position = target + x
            velocity = e * wd * (b * c - d * s) - zeta * omega * x
        }

        let settled = abs(position - target) < 5e-4 * max(1.0, abs(target)) && abs(velocity) < 0.005
        if settled {
            position = target
            velocity = 0
        }
        return !settled
    }

    static func dropletStretch(velocityX: Double, referenceSpeed: Double = 1200) -> (scaleX: Double, scaleY: Double) {
        let speed = min(1.0, abs(velocityX) / max(referenceSpeed, 1))
        return (1.0 + speed * 0.22, 1.0 - speed * 0.075)
    }
}

// MARK: - Resting Optical Glass Pill (Adaptive Light Warm-Paper & Dark Obsidian)

struct BilineOpticalPill: View {
    var cornerRadius: CGFloat = 10
    var accent: Color = BilineTheme.warmGold
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        ZStack {
            shape.fill(
                LinearGradient(
                    colors: colorScheme == .dark
                        ? [
                            Color(hex: "#F6CE69").opacity(0.30),
                            Color(hex: "#D79836").opacity(0.20),
                            Color.white.opacity(0.08),
                        ]
                        : [
                            Color.white.opacity(0.96),
                            Color(hex: "#FDF4DE").opacity(0.92),
                            Color.white.opacity(0.88),
                        ],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                )
            )
            // Curved inner top meniscus specular highlight
            shape.inset(by: 1)
                .fill(
                    LinearGradient(
                        colors: [
                            Color.white.opacity(colorScheme == .dark ? 0.24 : 0.80),
                            Color.clear,
                        ],
                        startPoint: .top,
                        endPoint: .center
                    )
                )
            // Chromatic warm-gold + studio-teal Fresnel rim
            shape.strokeBorder(
                LinearGradient(
                    colors: [
                        Color.white.opacity(colorScheme == .dark ? 0.62 : 0.98),
                        accent.opacity(colorScheme == .dark ? 0.65 : 0.56),
                        BilineTheme.teal.opacity(colorScheme == .dark ? 0.34 : 0.26),
                        Color.white.opacity(colorScheme == .dark ? 0.28 : 0.72),
                    ],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                ),
                lineWidth: 1.0
            )
        }
        .shadow(color: accent.opacity(colorScheme == .dark ? 0.26 : 0.18), radius: 7, y: 2)
    }
}

// MARK: - Interactive Press-and-Drag Magnifying Optical Sliding Lens Bar

struct BilineOpticalSlidingLensBar<Option: Hashable & Identifiable, LabelContent: View>: View {
    let options: [Option]
    @Binding var selection: Option
    var cornerRadius: CGFloat = 10
    var spacing: CGFloat = 4
    var accent: Color = BilineTheme.warmGold
    var commitsLiveWhileDragging: Bool = true
    var onBeforeSwitch: (() -> Void)? = nil
    @ViewBuilder let label: (_ option: Option, _ isSelected: Bool, _ isHovering: Bool) -> LabelContent

    @StateObject private var controller = BilineSlidingLensController()
    @State private var hoveredOption: Option?
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let count = max(1, options.count)
        let selectedIndex = options.firstIndex(of: selection) ?? 0

        GeometryReader { proxy in
            let size = proxy.size
            let totalSpacing = spacing * CGFloat(max(0, count - 1))
            let slotWidth = max(1, (size.width - totalSpacing) / CGFloat(count))
            let targetCenterX = slotCenterX(index: selectedIndex, slotWidth: slotWidth)

            let lensCenterX = controller.isInitialized ? controller.centerX : targetCenterX
            let press = controller.press
            let glow = controller.landingGlow
            let stretch = BilineLensSpring.dropletStretch(velocityX: controller.velocityX)
            let liveClear = min(1.0, max(0.0, press))
            let isTravelingOrDragging = controller.isDragging || liveClear > 0.04

            let baseW = slotWidth + 6.0 * liveClear
            let baseH = size.height + 4.0 * liveClear
            let lensW = baseW * CGFloat(stretch.scaleX)
            let lensH = baseH * CGFloat(stretch.scaleY)
            let lensRadius = min(cornerRadius + 3.0 * liveClear, lensH * 0.48)
            let lensShape = RoundedRectangle(cornerRadius: lensRadius, style: .continuous)

            ZStack {
                // 1) Resting optical pill sits BEHIND labels so text stays razor-sharp at rest.
                let restOpacity = max(0, 1.0 - liveClear * 0.88)
                if restOpacity > 0.01 {
                    BilineOpticalPill(cornerRadius: cornerRadius, accent: accent)
                        .frame(width: slotWidth, height: size.height)
                        .position(x: lensCenterX, y: size.height / 2)
                        .opacity(restOpacity)
                        .allowsHitTesting(false)
                }

                // 2) Base track of options.
                HStack(spacing: spacing) {
                    ForEach(options) { option in
                        let isSelected = option == selection && !isTravelingOrDragging
                        let isHovering = hoveredOption == option
                        label(option, isSelected, isHovering)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                            .background {
                                if isHovering && option != selection && !controller.isDragging {
                                    RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                                        .fill(colorScheme == .dark ? Color.white.opacity(0.07) : Color.black.opacity(0.045))
                                }
                            }
                            .contentShape(Rectangle())
                            .accessibilityElement(children: .combine)
                            .accessibilityAddTraits(option == selection ? [.isButton, .isSelected] : .isButton)
                            .accessibilityAction {
                                if option != selection {
                                    onBeforeSwitch?()
                                    selection = option
                                    let idx = options.firstIndex(of: option) ?? 0
                                    let target = slotCenterX(index: idx, slotWidth: slotWidth)
                                    controller.slide(to: target, slotWidth: slotWidth)
                                }
                            }
                    }
                }
                .opacity(1.0 - 0.14 * liveClear)

                // 3) Live transparent magnifying optical crystal droplet while sliding or dragging!
                if liveClear > 0.01 || glow > 0.01 {
                    ZStack {
                        lensShape
                            .fill(
                                LinearGradient(
                                    colors: colorScheme == .dark
                                        ? [
                                            Color.black.opacity(0.18 * liveClear),
                                            accent.opacity(0.10 * liveClear),
                                            Color.black.opacity(0.14 * liveClear),
                                        ]
                                        : [
                                            Color.white.opacity(0.42 * liveClear),
                                            accent.opacity(0.10 * liveClear),
                                            Color.white.opacity(0.28 * liveClear),
                                        ],
                                    startPoint: .top,
                                    endPoint: .bottom
                                )
                            )
                            .shadow(
                                color: Color.black.opacity((colorScheme == .dark ? 0.34 : 0.14) * liveClear),
                                radius: 10 * liveClear,
                                y: 4 * liveClear
                            )

                        // Magnified optical pass-through clipped inside the curved sliding lens!
                        let anchorX = size.width > 1 ? min(max(lensCenterX / size.width, 0), 1) : 0.5
                        let magScale = 1.0 + 0.11 * liveClear
                        let chromaShift = CGFloat(min(1.2, abs(controller.velocityX) / 950.0)) * liveClear
                        ZStack {
                            if chromaShift > 0.15 {
                                magnifiedRow
                                    .colorMultiply(Color(red: 1.0, green: 0.80, blue: 0.62))
                                    .opacity(0.32 * liveClear)
                                    .offset(x: -chromaShift)
                                magnifiedRow
                                    .colorMultiply(Color(red: 0.66, green: 0.96, blue: 0.98))
                                    .opacity(0.32 * liveClear)
                                    .offset(x: chromaShift)
                            }
                            magnifiedRow
                        }
                        .frame(width: size.width, height: size.height)
                        .scaleEffect(x: magScale, y: magScale, anchor: UnitPoint(x: anchorX, y: 0.5))
                        .offset(x: size.width / 2 - lensCenterX, y: 0)
                        .frame(width: lensW, height: lensH)
                        .clipShape(lensShape)

                        // Curved top meniscus specular glaze
                        lensShape
                            .inset(by: 1.0)
                            .fill(
                                LinearGradient(
                                    stops: [
                                        .init(color: Color.white.opacity((colorScheme == .dark ? 0.36 : 0.65) * liveClear + 0.20 * glow), location: 0.0),
                                        .init(color: Color.white.opacity(0.08 * liveClear), location: 0.36),
                                        .init(color: Color.clear, location: 0.58),
                                        .init(color: Color.white.opacity(0.12 * liveClear), location: 1.0),
                                    ],
                                    startPoint: .top,
                                    endPoint: .bottom
                                )
                            )

                        // Sculpted iridescent Fresnel prism rim
                        lensShape
                            .strokeBorder(
                                AngularGradient(
                                    colors: [
                                        Color.white.opacity(0.88 * liveClear + 0.55 * glow),
                                        accent.opacity(0.70 * liveClear + 0.48 * glow),
                                        Color.white.opacity(0.30 * liveClear),
                                        BilineTheme.teal.opacity(0.62 * liveClear + 0.38 * glow),
                                        Color.white.opacity(0.88 * liveClear + 0.55 * glow),
                                    ],
                                    center: .center,
                                    angle: .degrees(-35 + Double(lensCenterX) * 0.18)
                                ),
                                lineWidth: 1.15
                            )
                    }
                    .frame(width: lensW, height: lensH)
                    .position(x: lensCenterX, y: size.height / 2)
                    .allowsHitTesting(false)
                }
            }
            .overlay {
                BilineLensScrubHitArea(
                    onHoverX: { x in
                        if let x {
                            let idx = indexForX(x, slotWidth: slotWidth, count: count)
                            hoveredOption = options[idx]
                        } else {
                            hoveredOption = nil
                        }
                    },
                    onDown: { x in
                        let minX = slotWidth / 2
                        let maxX = max(minX, size.width - slotWidth / 2)
                        let clampedX = min(max(x, minX), maxX)
                        let idx = indexForX(clampedX, slotWidth: slotWidth, count: count)
                        let tapped = options[idx]
                        if tapped != selection {
                            onBeforeSwitch?()
                            selection = tapped
                            let target = slotCenterX(index: idx, slotWidth: slotWidth)
                            controller.slide(to: target, slotWidth: slotWidth)
                        } else {
                            controller.beginPress(slotWidth: slotWidth)
                        }
                    },
                    onDrag: { x in
                        let minX = slotWidth / 2
                        let maxX = max(minX, size.width - slotWidth / 2)
                        let clampedX = min(max(x, minX), maxX)
                        controller.updateDrag(to: clampedX, slotWidth: slotWidth)
                        if commitsLiveWhileDragging {
                            let idx = indexForX(clampedX, slotWidth: slotWidth, count: count)
                            if options[idx] != selection {
                                onBeforeSwitch?()
                                selection = options[idx]
                            }
                        }
                    },
                    onUp: { x in
                        let minX = slotWidth / 2
                        let maxX = max(minX, size.width - slotWidth / 2)
                        let clampedX = min(max(x, minX), maxX)
                        let idx = indexForX(clampedX, slotWidth: slotWidth, count: count)
                        let chosen = options[idx]
                        let target = slotCenterX(index: idx, slotWidth: slotWidth)
                        let wasDragging = controller.isDragging
                        if chosen != selection {
                            onBeforeSwitch?()
                            selection = chosen
                        }
                        controller.endInteraction(targetX: target, slotWidth: slotWidth, wasDragging: wasDragging)
                    }
                )
            }
            .onAppear {
                controller.snap(to: targetCenterX, slotWidth: slotWidth)
            }
            .onChange(of: size) { _, newSize in
                let newSlot = max(1, (newSize.width - totalSpacing) / CGFloat(count))
                controller.snap(to: slotCenterX(index: selectedIndex, slotWidth: newSlot), slotWidth: newSlot)
            }
            .onChange(of: selection) { _, newSelection in
                let idx = options.firstIndex(of: newSelection) ?? 0
                let target = slotCenterX(index: idx, slotWidth: slotWidth)
                if !controller.isDragging {
                    controller.slide(to: target, slotWidth: slotWidth)
                }
            }
            .onChange(of: selectedIndex) { _, newIdx in
                let target = slotCenterX(index: newIdx, slotWidth: slotWidth)
                if !controller.isDragging {
                    controller.slide(to: target, slotWidth: slotWidth)
                }
            }
        }
    }

    private var magnifiedRow: some View {
        HStack(spacing: spacing) {
            ForEach(options) { option in
                label(option, true, false)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .accessibilityHidden(true)
    }

    private func slotCenterX(index: Int, slotWidth: CGFloat) -> CGFloat {
        CGFloat(index) * (slotWidth + spacing) + slotWidth / 2
    }

    private func indexForX(_ x: CGFloat, slotWidth: CGFloat, count: Int) -> Int {
        let step = max(1, slotWidth + spacing)
        let raw = Int(floor(x / step))
        return min(max(0, raw), max(0, count - 1))
    }
}

// MARK: - Spring Controller (Zero CPU at Rest)

@MainActor
private final class BilineSlidingLensController: ObservableObject {
    @Published private(set) var isInitialized = false
    @Published private(set) var centerX: CGFloat = 0
    @Published private(set) var velocityX: Double = 0
    @Published private(set) var press: Double = 0
    @Published private(set) var landingGlow: Double = 0
    @Published private(set) var isDragging = false

    private var springX = BilineLensSpring()
    private var springPress = BilineLensSpring()
    private var targetX: Double = 0
    private var slotWidth: Double = 80
    private var isPressedDown = false
    private var wasTraveling = false
    nonisolated(unsafe) private var timer: Timer?
    private var lastTick: TimeInterval = 0

    deinit {
        timer?.invalidate()
    }

    func snap(to x: CGFloat, slotWidth: CGFloat) {
        self.slotWidth = max(1, Double(slotWidth))
        targetX = Double(x)
        springX = BilineLensSpring(position: Double(x), velocity: 0)
        centerX = x
        velocityX = 0
        isInitialized = true
    }

    func beginPress(slotWidth: CGFloat) {
        self.slotWidth = max(1, Double(slotWidth))
        isPressedDown = true
        ensureTicker()
    }

    func updateDrag(to x: CGFloat, slotWidth: CGFloat) {
        self.slotWidth = max(1, Double(slotWidth))
        isDragging = true
        isPressedDown = true
        targetX = Double(x)
        ensureTicker()
    }

    func slide(to x: CGFloat, slotWidth: CGFloat) {
        self.slotWidth = max(1, Double(slotWidth))
        if !isInitialized {
            snap(to: x, slotWidth: slotWidth)
            return
        }
        targetX = Double(x)
        if abs(springX.position - targetX) > self.slotWidth * 0.08 {
            wasTraveling = true
        }
        ensureTicker()
    }

    func endInteraction(targetX x: CGFloat, slotWidth: CGFloat, wasDragging: Bool) {
        self.slotWidth = max(1, Double(slotWidth))
        isDragging = false
        isPressedDown = false
        targetX = Double(x)
        if wasDragging || abs(springX.position - targetX) > self.slotWidth * 0.08 {
            wasTraveling = true
        }
        ensureTicker()
    }

    private func ensureTicker() {
        guard timer == nil else { return }
        lastTick = ProcessInfo.processInfo.systemUptime
        let t = Timer(timeInterval: 1.0 / 60.0, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.tick()
            }
        }
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    private func tick() {
        let now = ProcessInfo.processInfo.systemUptime
        let dt = max(1.0 / 120.0, min(now - lastTick, 1.0 / 24.0))
        lastTick = now

        let omegaX = isDragging ? 36.0 : 30.0
        let zetaX = isDragging ? 0.86 : 0.80
        let movingX = springX.step(target: targetX, omega: omegaX, zeta: zetaX, dt: dt)

        let traveling = !isDragging && abs(springX.position - targetX) > slotWidth * 0.14
        if wasTraveling && !traveling && !isPressedDown {
            landingGlow = 0.80
            wasTraveling = false
        }

        let wantClearLens = isPressedDown || isDragging || traveling
        let movingPress = springPress.step(target: wantClearLens ? 1.0 : 0.0, omega: 24.0, zeta: 0.74, dt: dt)

        if landingGlow > 0.005 {
            landingGlow = max(0, landingGlow - dt * 2.8)
        } else {
            landingGlow = 0
        }

        centerX = CGFloat(springX.position)
        velocityX = springX.velocity
        press = max(0, min(1.15, springPress.position))

        if !isDragging && !isPressedDown && !movingX && !movingPress && landingGlow <= 0 {
            timer?.invalidate()
            timer = nil
            velocityX = 0
            press = 0
            landingGlow = 0
        }
    }
}

// MARK: - AppKit Hit Overlay (Prevents Window Drag Hijacking During Lens Scrub)

private struct BilineLensScrubHitArea: NSViewRepresentable {
    var onHoverX: (CGFloat?) -> Void
    var onDown: (CGFloat) -> Void
    var onDrag: (CGFloat) -> Void
    var onUp: (CGFloat) -> Void

    func makeNSView(context: Context) -> BilineLensScrubNSView {
        let view = BilineLensScrubNSView()
        update(view)
        return view
    }

    func updateNSView(_ view: BilineLensScrubNSView, context: Context) {
        update(view)
    }

    private func update(_ view: BilineLensScrubNSView) {
        view.onHoverX = onHoverX
        view.onDown = onDown
        view.onDrag = onDrag
        view.onUp = onUp
    }
}

private final class BilineLensScrubNSView: NSView {
    var onHoverX: ((CGFloat?) -> Void)?
    var onDown: ((CGFloat) -> Void)?
    var onDrag: ((CGFloat) -> Void)?
    var onUp: ((CGFloat) -> Void)?

    private var trackingArea: NSTrackingArea?
    private var downX: CGFloat = 0
    private var hasDragged = false

    override var mouseDownCanMoveWindow: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func updateTrackingAreas() {
        if let trackingArea { removeTrackingArea(trackingArea) }
        let area = NSTrackingArea(
            rect: .zero,
            options: [.mouseEnteredAndExited, .mouseMoved, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingArea = area
        super.updateTrackingAreas()
    }

    override func mouseEntered(with event: NSEvent) { onHoverX?(localX(event)) }
    override func mouseMoved(with event: NSEvent) { onHoverX?(localX(event)) }
    override func mouseExited(with event: NSEvent) { onHoverX?(nil) }

    override func mouseDown(with event: NSEvent) {
        let x = localX(event)
        downX = x
        hasDragged = false
        onDown?(x)
    }

    override func mouseDragged(with event: NSEvent) {
        let x = localX(event)
        if abs(x - downX) >= 3 || hasDragged {
            hasDragged = true
            onDrag?(x)
        }
    }

    override func mouseUp(with event: NSEvent) {
        onUp?(localX(event))
        hasDragged = false
    }

    private func localX(_ event: NSEvent) -> CGFloat {
        convert(event.locationInWindow, from: nil).x
    }
}

// MARK: - Reusable Optical Glass Segmented Control (Same Draggable Liquid-Glass Pill as Bottom Dock!)

enum BilingualTrackOrderOption: String, CaseIterable, Hashable, Identifiable {
    case targetTop = "target_top"
    case sourceTop = "source_top"

    var id: String { rawValue }

    var label: String {
        switch self {
        case .targetTop: return "译文在上 · 原文在下"
        case .sourceTop: return "原文在上 · 译文在下"
        }
    }

    var swapTrackOrder: Bool { self == .sourceTop }

    static func from(swapTrackOrder: Bool) -> BilingualTrackOrderOption {
        swapTrackOrder ? .sourceTop : .targetTop
    }
}

struct BilineOpticalSegmentedControl<Option: Hashable & Identifiable>: View {
    let options: [Option]
    @Binding var selection: Option
    let title: (Option) -> String
    var height: CGFloat = 34
    var fontSize: CGFloat = 13
    var accent: Color = BilineTheme.warmGold
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let isDark = colorScheme == .dark
        let trackShape = RoundedRectangle(cornerRadius: 10, style: .continuous)

        BilineOpticalSlidingLensBar(
            options: options,
            selection: $selection,
            cornerRadius: 7.5,
            spacing: 4,
            accent: accent,
            commitsLiveWhileDragging: true
        ) { option, isSelected, isHovering in
            Text(title(option))
                .font(.system(size: fontSize, weight: isSelected ? .bold : .medium))
                .lineLimit(1)
                .minimumScaleFactor(0.9)
                .foregroundStyle(
                    isSelected
                        ? (isDark ? Color.white : Color(hex: "#1C1610"))
                        : (isHovering ? BilineTheme.paperWhite : BilineTheme.textSecondary)
                )
        }
        .frame(height: height)
        .padding(3)
        .background {
            trackShape.fill(
                LinearGradient(
                    colors: isDark
                        ? [Color(hex: "#23212A"), Color(hex: "#1B1A22")]
                        : [Color(hex: "#EAE4D8"), Color(hex: "#E2DACB")],
                    startPoint: .top,
                    endPoint: .bottom
                )
            )
        }
        .overlay(
            trackShape.strokeBorder(
                isDark ? Color.white.opacity(0.14) : BilineTheme.border.opacity(0.95),
                lineWidth: 0.9
            )
        )
    }
}
