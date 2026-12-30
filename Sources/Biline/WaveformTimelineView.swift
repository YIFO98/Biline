import SwiftUI
import AppKit
import BilineCore

// MARK: - DaVinci Resolve-Style Wheel & Trackpad Gesture Bridge (Shift+Scroll Horizontal Pan + Option/Pinch Zoom)

private struct TimelineWheelGestureBridge: NSViewRepresentable {
    var enabled: Bool
    var onHorizontalPanPixels: (CGFloat) -> Void
    var onZoomAtLocalX: (CGFloat, CGFloat) -> Void // (scaleFactor, localX)

    func makeCoordinator() -> Coordinator {
        Coordinator(onHorizontalPanPixels: onHorizontalPanPixels, onZoomAtLocalX: onZoomAtLocalX)
    }

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        context.coordinator.enabled = enabled
        context.coordinator.attach(to: view)
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        context.coordinator.enabled = enabled
        context.coordinator.hostView = nsView
        context.coordinator.onHorizontalPanPixels = onHorizontalPanPixels
        context.coordinator.onZoomAtLocalX = onZoomAtLocalX
    }

    static func dismantleNSView(_ nsView: NSView, coordinator: Coordinator) {
        coordinator.detach()
    }

    @MainActor
    final class Coordinator {
        var enabled = true
        weak var hostView: NSView?
        var onHorizontalPanPixels: (CGFloat) -> Void
        var onZoomAtLocalX: (CGFloat, CGFloat) -> Void
        private var scrollMonitor: Any?
        private var magnifyMonitor: Any?

        init(
            onHorizontalPanPixels: @escaping (CGFloat) -> Void,
            onZoomAtLocalX: @escaping (CGFloat, CGFloat) -> Void
        ) {
            self.onHorizontalPanPixels = onHorizontalPanPixels
            self.onZoomAtLocalX = onZoomAtLocalX
        }

        func attach(to view: NSView) {
            self.hostView = view
            if scrollMonitor == nil {
                scrollMonitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { [weak self] event in
                    guard let self else { return event }
                    return self.handleScroll(event)
                }
            }
            if magnifyMonitor == nil {
                magnifyMonitor = NSEvent.addLocalMonitorForEvents(matching: .magnify) { [weak self] event in
                    guard let self else { return event }
                    return self.handleMagnify(event)
                }
            }
        }

        func detach() {
            if let scrollMonitor { NSEvent.removeMonitor(scrollMonitor) }
            if let magnifyMonitor { NSEvent.removeMonitor(magnifyMonitor) }
            scrollMonitor = nil
            magnifyMonitor = nil
            hostView = nil
        }

        private func localPoint(for event: NSEvent) -> CGPoint? {
            guard enabled, let host = hostView,
                  let win = host.window,
                  event.window === win,
                  win.isKeyWindow, win.attachedSheet == nil,
                  NSApp.modalWindow == nil, NSApp.mainMenu?.highlightedItem == nil else {
                return nil
            }
            let pt = host.convert(event.locationInWindow, from: nil)
            return host.bounds.contains(pt) ? pt : nil
        }

        private func handleScroll(_ event: NSEvent) -> NSEvent? {
            guard let pt = localPoint(for: event) else { return event }
            let mods = event.modifierFlags.intersection([.shift, .option, .command, .control])
            let dx = event.scrollingDeltaX
            let dy = event.scrollingDeltaY
            let preciseScale: CGFloat = event.hasPreciseScrollingDeltas ? 1.0 : 14.0

            // Option + Scroll or Cmd + Scroll → DaVinci timeline zoom around cursor X
            if mods.contains(.option) || mods.contains(.command) {
                let rawDelta = abs(dy) >= abs(dx) ? dy : dx
                guard abs(rawDelta) > 0.01 else { return nil }
                let factor = max(0.65, min(1.5, 1.0 + (rawDelta * (event.hasPreciseScrollingDeltas ? 0.008 : 0.08))))
                DispatchQueue.main.async {
                    self.onZoomAtLocalX(factor, pt.x)
                }
                return nil
            }

            // Shift + Scroll (mouse wheel or trackpad) → DaVinci horizontal pan (handles macOS swapping dy → dx on Shift!)
            if mods.contains(.shift) {
                let combined = (abs(dx) >= abs(dy) ? dx : dy) * preciseScale * 1.35
                guard abs(combined) > 0.01 else { return nil }
                DispatchQueue.main.async {
                    self.onHorizontalPanPixels(-combined)
                }
                return nil
            }

            // Plain 2-finger horizontal swipe OR vertical mouse scroll directly over the timeline → smooth horizontal pan
            let panDelta: CGFloat
            if abs(dx) > abs(dy) * 0.6 && abs(dx) > 0.1 {
                panDelta = -dx * preciseScale
            } else if abs(dy) > 0.1 {
                panDelta = -dy * preciseScale
            } else {
                return event
            }
            DispatchQueue.main.async {
                self.onHorizontalPanPixels(panDelta)
            }
            return nil
        }

        private func handleMagnify(_ event: NSEvent) -> NSEvent? {
            guard let pt = localPoint(for: event) else { return event }
            let factor = max(0.6, min(1.6, 1.0 + event.magnification))
            DispatchQueue.main.async {
                self.onZoomAtLocalX(factor, pt.x)
            }
            return nil
        }
    }
}

// MARK: - Viewport-Windowed DaVinci-Style Magnetic Waveform & Subtitle Timeline

struct WaveformTimelineView: View {
    @EnvironmentObject var state: AppState
    @State private var pixelsPerSecond: CGFloat = 85
    @State private var viewportStartSec: Double = 0
    @State private var draggingCueId: UUID?
    @State private var dragEdge: DragEdge?
    @State private var dragInitialMs: Int = 0
    @State private var showShortcutPopover: Bool = false

    enum DragEdge { case start, end }

    static func playheadX(milliseconds: Int, start: Double, scale: CGFloat, width: CGFloat) -> CGFloat? {
        let x = (Double(milliseconds) / 1000 - start) * scale
        return x >= 0 && x <= width ? x : nil
    }

    private var minPPS: CGFloat { min(12, TimelineMath.fitScale(width: 320, duration: totalDurationSec)) }
    private let maxPPS: CGFloat = 240

    private var totalDurationSec: Double {
        max(10.0, Double(state.mediaDurationMs) / 1000.0, state.waveform?.durationSeconds ?? 0)
    }

    var body: some View {
        VStack(spacing: 0) {
            // Prominent DaVinci-Style Timeline Header & Calibration Action Dock
            HStack(spacing: 10) {
                HStack(spacing: 6) {
                    Image(systemName: "waveform")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundColor(BilineTheme.warmGold)
                    Text("声纹时间轴")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundColor(BilineTheme.paperWhite)
                }

                Button {
                    state.magneticSnapEnabled.toggle()
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: state.magneticSnapEnabled ? "checkmark.square.fill" : "square")
                            .font(.system(size: 12.5))
                            .foregroundColor(state.magneticSnapEnabled ? BilineTheme.warmGold : BilineTheme.textMuted)
                        Text("磁吸 (N)")
                            .font(.system(size: 12.5, weight: state.magneticSnapEnabled ? .semibold : .medium))
                            .foregroundColor(state.magneticSnapEnabled ? BilineTheme.paperWhite : BilineTheme.textSecondary)
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4.5)
                    .background(state.magneticSnapEnabled ? BilineTheme.warmGold.opacity(0.12) : BilineTheme.cardBg.opacity(0.6))
                    .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                }
                .buttonStyle(.plain)
                .help("拖动字幕边缘时自动吸附播放头与相邻句边界（快捷键 N）")

                // Elevated High-Visibility Timeline Calibration Dock ("重新对轴 · 波形对齐 · 防重叠")
                HStack(spacing: 6) {
                    Text("对轴校准")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundColor(BilineTheme.warmGold)
                        .padding(.leading, 4)

                    if state.activeProject?.videoPath != nil && !state.cues.isEmpty {
                        Button {
                            state.startOfflineTimelineRecalibration()
                        } label: {
                            HStack(spacing: 4.5) {
                                Image(systemName: "scope")
                                    .font(.system(size: 12.5, weight: .bold))
                                Text("重新对轴 · $0")
                                    .font(.system(size: 12.5, weight: .bold))
                            }
                            .foregroundColor(Color(hex: "#191510"))
                            .padding(.horizontal, 11)
                            .padding(.vertical, 5)
                            .background(
                                LinearGradient(
                                    colors: [Color(hex: "#F6C95E"), Color(hex: "#DFAA3C")],
                                    startPoint: .top,
                                    endPoint: .bottom
                                )
                            )
                            .clipShape(Capsule())
                            .shadow(color: BilineTheme.warmGold.opacity(0.22), radius: 3, y: 1)
                        }
                        .buttonStyle(.plain)
                        .disabled(state.hasActiveRunningTask)
                        .opacity(state.hasActiveRunningTask ? 0.5 : 1.0)
                        .help("本机 Metal 离线深度校准全片时间轴（$0.00 不耗 API，自动修复跨语种错轴、合并碎词并补齐云端漏块）")
                    }

                    Button {
                        state.snapAllCuesToWaveform()
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "wand.and.stars")
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundColor(BilineTheme.teal)
                            Text("波形对齐")
                                .font(.system(size: 12.5, weight: .semibold))
                                .foregroundColor(BilineTheme.paperWhite)
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background(BilineTheme.teal.opacity(0.14))
                        .overlay(Capsule().stroke(BilineTheme.teal.opacity(0.45), lineWidth: 0.8))
                        .clipShape(Capsule())
                    }
                    .buttonStyle(.plain)
                    .disabled(state.cues.isEmpty || state.hasActiveRunningTask)
                    .help("将所有字幕起止点微调吸附到最近的人声波形边缘（±260ms）")

                    Button {
                        state.fixAllOverlaps()
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "checkmark.shield.fill")
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundColor(BilineTheme.green)
                            Text("防重叠")
                                .font(.system(size: 12.5, weight: .semibold))
                                .foregroundColor(BilineTheme.paperWhite)
                        }
                        .padding(.horizontal, 9)
                        .padding(.vertical, 4.5)
                        .background(BilineTheme.green.opacity(0.13))
                        .overlay(Capsule().stroke(BilineTheme.green.opacity(0.42), lineWidth: 0.8))
                        .clipShape(Capsule())
                    }
                    .buttonStyle(.plain)
                    .disabled(state.cues.isEmpty || state.hasActiveRunningTask)
                    .help("一键消除全片所有重叠时间码，确保相邻字幕至少留出 40ms 安全间隙")

                    if state.activeProject?.videoPath != nil && !state.cues.isEmpty {
                        Button {
                            state.openGapRescueSheet()
                        } label: {
                            HStack(spacing: 4) {
                                Image(systemName: "waveform.badge.magnifyingglass")
                                    .font(.system(size: 11.5, weight: .semibold))
                                    .foregroundColor(BilineTheme.warmGold)
                                Text("查漏补转")
                                    .font(.system(size: 12, weight: .semibold))
                                    .foregroundColor(BilineTheme.paperWhite)
                            }
                            .padding(.horizontal, 9)
                            .padding(.vertical, 4.5)
                            .background(BilineTheme.warmGold.opacity(0.12))
                            .overlay(Capsule().stroke(BilineTheme.warmGold.opacity(0.42), lineWidth: 0.8))
                            .clipShape(Capsule())
                        }
                        .buttonStyle(.plain)
                        .disabled(state.hasActiveRunningTask)
                        .help("扫描全片声纹疑似漏句区间（⇧⌘G · 支持多语种混剪预听与批量局部补转）")
                    }

                    if state.cues.count >= 2 {
                        Button {
                            state.openSmartMergeSheet()
                        } label: {
                            HStack(spacing: 4) {
                                Image(systemName: "arrow.triangle.merge")
                                    .font(.system(size: 11.5, weight: .semibold))
                                    .foregroundColor(BilineTheme.warmGold)
                                Text("碎句合并")
                                    .font(.system(size: 12, weight: .semibold))
                                    .foregroundColor(BilineTheme.paperWhite)
                            }
                            .padding(.horizontal, 9)
                            .padding(.vertical, 4.5)
                            .background(BilineTheme.cardBg)
                            .overlay(Capsule().stroke(BilineTheme.borderSubtle, lineWidth: 0.8))
                            .clipShape(Capsule())
                        }
                        .buttonStyle(.plain)
                        .disabled(state.hasActiveRunningTask)
                        .help("智能识别超短碎句与被拆专名，预览双语和实际宽度后批量合并（⌥⌘M · 支持 ⌥⌘Z 局部撤销，最多 8 步）")
                    }
                }
                .padding(.horizontal, 6)
                .padding(.vertical, 3)
                .background(BilineTheme.cardElevated.opacity(0.75))
                .overlay(
                    Capsule()
                        .stroke(BilineTheme.warmGold.opacity(0.38), lineWidth: 1)
                )
                .clipShape(Capsule())

                // Subtle DaVinci Shortcut Legend Popover
                Button {
                    showShortcutPopover.toggle()
                } label: {
                    HStack(spacing: 3.5) {
                        Image(systemName: "keyboard")
                            .font(.system(size: 10))
                        Text("达芬奇键位")
                            .font(.system(size: 10.5, weight: .medium))
                    }
                    .foregroundColor(BilineTheme.textSecondary)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3)
                    .background(BilineTheme.cardBg)
                    .overlay(Capsule().stroke(BilineTheme.borderSubtle, lineWidth: 1))
                    .clipShape(Capsule())
                }
                .buttonStyle(.plain)
                .popover(isPresented: $showShortcutPopover, arrowEdge: .top) {
                    davinciShortcutCheatSheet
                }

                Spacer()

                Button {
                    state.requestTimelineZoomFit()
                } label: {
                    Text("全片 (⇧Z)")
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundColor(BilineTheme.textSecondary)
                }
                .buttonStyle(.bordered)
                .controlSize(.mini)
                .help("缩放时间轴以完整显示全片（Shift+Z）")

                HStack(spacing: 5) {
                    Button {
                        state.requestTimelineZoom(factor: 0.78)
                    } label: {
                        Image(systemName: "minus.magnifyingglass")
                            .font(.system(size: 10.5))
                            .foregroundColor(BilineTheme.textMuted)
                    }
                    .buttonStyle(.plain)
                    .help("缩小时间轴（G 或 Option+滚轮）")

                    Slider(value: $pixelsPerSecond, in: minPPS...maxPPS)
                        .frame(width: 84)
                        .tint(BilineTheme.warmGold)

                    Button {
                        state.requestTimelineZoom(factor: 1.28)
                    } label: {
                        Image(systemName: "plus.magnifyingglass")
                            .font(.system(size: 10.5))
                            .foregroundColor(BilineTheme.textMuted)
                    }
                    .buttonStyle(.plain)
                    .help("放大时间轴（H 或 Option+滚轮）")
                }

                Text(PacificTime.formatTimecode(ms: state.currentTimeMs))
                    .font(.system(size: 11, weight: .semibold, design: .monospaced))
                    .foregroundColor(BilineTheme.warmGold)
                    .frame(width: 68, alignment: .trailing)
            }
            .padding(.horizontal, 14)
            .frame(height: 38)
            .background(BilineTheme.panelBg)
            .focusEffectDisabled()

            Divider().background(BilineTheme.border)

            // Fixed-Viewport 120fps Canvas + Native Shift-Scroll & Option-Zoom Support
            GeometryReader { geo in
                let viewW = max(320, geo.size.width)
                let visibleDuration = Double(viewW / pixelsPerSecond)
                let maxStart = max(0, totalDurationSec - visibleDuration)
                let startSec = min(max(0, viewportStartSec), maxStart)
                let endSec = startSec + visibleDuration
                let trackHeight = max(1, geo.size.height - (maxStart > 0.5 ? 16 : 0))
                let ruleHeight = min(20, max(12, trackHeight * 0.20))
                let clipHeight = min(70, max(24, (trackHeight - ruleHeight) * 0.4))
                let waveHeight = max(1, trackHeight - ruleHeight - clipHeight)

                VStack(spacing: 0) {
                    ZStack(alignment: .topLeading) {
                        VStack(spacing: 0) {
                            rulerCanvas(startSec: startSec, endSec: endSec)
                                .frame(height: ruleHeight)
                                .contentShape(Rectangle())
                                .gesture(scrubGesture(startSec: startSec))

                            waveformCanvas(startSec: startSec, endSec: endSec)
                                .frame(height: waveHeight)
                                .contentShape(Rectangle())
                                .gesture(scrubGesture(startSec: startSec))

                            if pixelsPerSecond < 12 {
                                // Thousands of separate 32pt labels would overlap in the fit view.
                                Canvas { ctx, size in
                                    for cue in state.cues where cue.endSeconds >= startSec && cue.startSeconds <= endSec {
                                        let x = CGFloat(cue.startSeconds - startSec) * pixelsPerSecond
                                        let width = max(1, CGFloat(cue.durationSeconds) * pixelsPerSecond - 0.5)
                                        let rect = CGRect(x: x, y: 4, width: width, height: max(1, size.height - 8))
                                        let color = cue.id == state.selectedCueId ? BilineTheme.warmGold : BilineTheme.textMuted
                                        ctx.fill(Path(rect), with: .color(color))
                                    }
                                }
                                .frame(height: clipHeight)
                                .contentShape(Rectangle())
                                .gesture(scrubGesture(startSec: startSec))
                            } else {
                                subtitleClipsTrack(startSec: startSec, endSec: endSec, height: clipHeight)
                                    .frame(height: clipHeight)
                            }
                        }

                        // Golden Playhead Needle
                        if let playheadX = Self.playheadX(milliseconds: state.currentTimeMs, start: startSec,
                                                          scale: pixelsPerSecond, width: viewW) {
                            VStack(spacing: 0) {
                                Image(systemName: "arrowtriangle.down.fill")
                                    .font(.system(size: 8.5))
                                    .foregroundColor(BilineTheme.warmGold)
                                    .offset(y: 2)
                                Rectangle()
                                    .fill(BilineTheme.warmGold)
                                    .frame(width: 1.5, height: max(0, trackHeight - 8.5))
                            }
                            .offset(x: playheadX - 4.5)
                            .allowsHitTesting(false)
                        }
                    }
                    .frame(width: viewW, height: trackHeight, alignment: .topLeading)
                    .clipped()
                    .contentShape(Rectangle())

                    // Slim Horizontal Viewport Pan Bar for Long Videos
                    if maxStart > 0.5 {
                        HStack(spacing: 8) {
                            Slider(
                                value: Binding(
                                    get: { startSec },
                                    set: { viewportStartSec = $0 }
                                ),
                                in: 0...maxStart
                            )
                            .controlSize(.mini)
                            .tint(BilineTheme.textMuted)
                        }
                        .padding(.horizontal, 12)
                        .frame(height: 16)
                        .background(BilineTheme.panelBg.opacity(0.6))
                    }
                }
                .background(BilineTheme.canvasBg)
                .overlay(
                    TimelineWheelGestureBridge(
                        enabled: !state.showCinemaPreview && !showShortcutPopover,
                        onHorizontalPanPixels: { deltaPx in
                            let limit = max(0, totalDurationSec - Double(viewW / pixelsPerSecond))
                            let delta = Double(deltaPx / pixelsPerSecond)
                            viewportStartSec = min(limit, max(0, min(limit, viewportStartSec) + delta))
                        },
                        onZoomAtLocalX: { factor, localX in
                            zoom(factor: factor, anchor: localX, width: viewW)
                        }
                    )
                    .allowsHitTesting(false)
                )
                .onChange(of: state.currentTimeMs) { _, newMs in
                    let sec = Double(newMs) / 1000.0
                    let margin = visibleDuration * 0.12
                    if sec < startSec + margin * 0.2 || sec > endSec - margin {
                        viewportStartSec = min(maxStart, max(0, sec - visibleDuration * 0.25))
                    }
                }
                .onChange(of: state.timelineZoomStepNonce) { _, _ in
                    let playheadSec = Double(state.currentTimeMs) / 1000.0
                    let anchorX: CGFloat = (playheadSec >= startSec && playheadSec <= endSec)
                        ? CGFloat(playheadSec - startSec) * pixelsPerSecond
                        : viewW * 0.45
                    zoom(factor: CGFloat(state.timelineZoomStepFactor), anchor: anchorX, width: viewW)
                }
                .onChange(of: state.timelineZoomFitNonce) { _, _ in
                    let fitPPS = min(maxPPS, TimelineMath.fitScale(width: viewW, duration: totalDurationSec))
                    pixelsPerSecond = fitPPS
                    viewportStartSec = 0
                }
            }
        }
    }

    private func zoom(factor: CGFloat, anchor: CGFloat, width: CGFloat) {
        let next = min(maxPPS, max(minPPS, pixelsPerSecond * factor))
        viewportStartSec = TimelineMath.zoomStart(
            start: viewportStartSec, scale: pixelsPerSecond, newScale: next,
            anchor: anchor, width: width, duration: totalDurationSec
        )
        pixelsPerSecond = next
    }

    private var davinciShortcutCheatSheet: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "keyboard.fill")
                    .font(.system(size: 12))
                    .foregroundColor(BilineTheme.warmGold)
                Text("达芬奇剪辑键位（匹配你的 Resolve-BD 预设）")
                    .font(.system(size: 12.5, weight: .bold))
                    .foregroundColor(BilineTheme.paperWhite)
            }

            Divider().opacity(0.6)

            VStack(alignment: .leading, spacing: 5) {
                shortcutRow("Space", "播放 / 暂停")
                shortcutRow("J / K / L", "倒放加速 / 停止 / 正向快进")
                shortcutRow("← / → · ⇧← / ⇧→", "逐帧微调（±1 帧）· 快速步进（±10 帧）")
                shortcutRow("↑ / ↓", "跳转上一句 / 下一句字幕")
                shortcutRow("Shift + 滚轮 / 触控板", "水平平移时间轴")
                shortcutRow("Option + 滚轮 / 双指捏合", "以鼠标为中心缩放时间轴")
                shortcutRow("G / H · ⇧Z", "缩小 / 放大时间轴 · 一键适配全片")
                shortcutRow("N", "开启 / 关闭人声波形磁吸")
                shortcutRow("Q / W · C", "吸附当前句入点 / 出点 · 在播放头拆句")
                shortcutRow("⇧F / P · 双击画面", "放大查阅（影院级缩放审片，Esc 退出）")
            }

            Text("注：在左侧编辑字幕文字时不会触发单键快捷键，安心打字。")
                .font(.system(size: 10.5))
                .foregroundColor(BilineTheme.textMuted)
                .padding(.top, 2)
        }
        .padding(14)
        .frame(width: 340)
        .background(BilineTheme.panelBg)
    }

    private func shortcutRow(_ keys: String, _ desc: String) -> some View {
        HStack(spacing: 8) {
            Text(keys)
                .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                .foregroundColor(BilineTheme.warmGold)
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(BilineTheme.warmGold.opacity(0.12))
                .clipShape(RoundedRectangle(cornerRadius: 4))
                .frame(minWidth: 120, alignment: .leading)
            Text(desc)
                .font(.system(size: 11))
                .foregroundColor(BilineTheme.textSecondary)
            Spacer(minLength: 0)
        }
    }

    private func scrubGesture(startSec: Double) -> some Gesture {
        DragGesture(minimumDistance: 0)
            .onChanged { value in
                let sec = max(0, min(totalDurationSec, startSec + Double(value.location.x / pixelsPerSecond)))
                state.seek(toMs: Int((sec * 1000.0).rounded()))
            }
    }

    private func rulerCanvas(startSec: Double, endSec: Double) -> some View {
        Canvas { ctx, size in
            let ticks: [Double] = [1, 2, 5, 10, 15, 30, 60, 120, 300, 600, 900, 1800, 3600]
            let stepSec = ticks.first { $0 * Double(pixelsPerSecond) >= 66 } ?? ceil(66 / Double(pixelsPerSecond))
            let firstTick = floor(startSec / stepSec) * stepSec
            var t = max(0, firstTick)
            while t <= endSec + stepSec {
                let x = CGFloat(t - startSec) * pixelsPerSecond
                if x >= -20 && x <= size.width + 20 {
                    var path = Path()
                    path.move(to: CGPoint(x: x, y: size.height - 6))
                    path.addLine(to: CGPoint(x: x, y: size.height))
                    ctx.stroke(path, with: .color(BilineTheme.border), lineWidth: 1)

                    let label = Text(PacificTime.formatTimecode(ms: Int(t * 1000)).dropLast(3))
                        .font(.system(size: 9.5, design: .monospaced))
                        .foregroundColor(BilineTheme.textMuted)
                    ctx.draw(label, at: CGPoint(x: x + 18, y: 7))
                }
                t += stepSec
            }
        }
    }

    private func waveformCanvas(startSec: Double, endSec: Double) -> some View {
        Canvas { ctx, size in
            let midY = size.height / 2
            guard let wf = state.waveform, !wf.peaks.isEmpty else { return }

            let startMs = Int(startSec * 1000)
            let endMs = Int(endSec * 1000)

            for (sMs, eMs) in wf.speechRegionsMs where eMs >= startMs && sMs <= endMs {
                let sx = CGFloat(Double(sMs) / 1000.0 - startSec) * pixelsPerSecond
                let ex = CGFloat(Double(eMs) / 1000.0 - startSec) * pixelsPerSecond
                let rect = CGRect(x: sx, y: 2, width: max(2, ex - sx), height: size.height - 4)
                ctx.fill(Path(roundedRect: rect, cornerRadius: 3), with: .color(BilineTheme.teal.opacity(0.08)))
            }

            let activeCue = state.selectedCue
            let startIdx = max(0, Int(floor(startSec * wf.samplesPerSecond)))
            let endIdx = min(wf.peaks.count, Int(ceil(endSec * wf.samplesPerSecond)) + 1)
            let step = max(1, Int((3.5 * CGFloat(wf.samplesPerSecond) / pixelsPerSecond).rounded()))

            if startIdx < endIdx {
                for i in stride(from: startIdx, to: endIdx, by: step) {
                    let sec = Double(i) / wf.samplesPerSecond
                    let ms = Int(sec * 1000)
                    let x = CGFloat(sec - startSec) * pixelsPerSecond
                    let peak = wf.peaks[i..<min(i + step, endIdx)].max() ?? 0
                    let h = max(3, CGFloat(peak) * (size.height - 8))
                    let inSelected = activeCue.map { ms >= $0.startMs && ms <= $0.endMs } ?? false
                    let color = inSelected ? BilineTheme.warmGold : (peak > 0.16 ? BilineTheme.textSecondary.opacity(0.65) : BilineTheme.border)
                    let bar = CGRect(x: x, y: midY - h / 2, width: 2.4, height: h)
                    ctx.fill(Path(roundedRect: bar, cornerRadius: 1.2), with: .color(color))
                }
            }
        }
    }

    private func subtitleClipsTrack(startSec: Double, endSec: Double, height: CGFloat) -> some View {
        let visibleCues = state.cues.filter { $0.endSeconds >= startSec && $0.startSeconds <= endSec }
        return ZStack(alignment: .topLeading) {
            Rectangle().fill(BilineTheme.panelBg.opacity(0.55))
                .contentShape(Rectangle())
                .gesture(scrubGesture(startSec: startSec))
            ForEach(visibleCues) { cue in
                let x = CGFloat(cue.startSeconds - startSec) * pixelsPerSecond
                let clipW = max(32, CGFloat(cue.durationSeconds) * pixelsPerSecond)
                let isSelected = (cue.id == state.selectedCueId)
                let hasWarn = cue.flags.contains(.zhTooLong) || cue.flags.contains(.overlap)

                HStack(spacing: 0) {
                    Rectangle()
                        .fill(isSelected ? BilineTheme.warmGold : Color.clear)
                        .frame(width: 6)
                        .contentShape(Rectangle())
                        .gesture(trimGesture(for: cue, edge: .start))

                    VStack(alignment: .leading, spacing: 1.5) {
                        Text("#\(cue.index) \(cue.targetText.isEmpty ? cue.sourceText : cue.targetText)")
                            .font(.system(size: 10.5, weight: .semibold))
                            .foregroundColor(isSelected ? BilineTheme.warmGold : BilineTheme.paperWhite)
                            .lineLimit(1)
                        if height >= 35 && !cue.sourceText.isEmpty && !cue.targetText.isEmpty {
                            Text(cue.sourceText)
                                .font(.system(size: 9))
                                .foregroundColor(BilineTheme.textSecondary)
                                .lineLimit(1)
                        }
                    }
                    .padding(.horizontal, 5)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                    .onTapGesture {
                        state.selectedCueId = cue.id
                        state.seek(toMs: cue.startMs, fromCueSelection: true)
                    }

                    Rectangle()
                        .fill(isSelected ? BilineTheme.warmGold : Color.clear)
                        .frame(width: 6)
                        .contentShape(Rectangle())
                        .gesture(trimGesture(for: cue, edge: .end))
                }
                .frame(width: clipW, height: max(16, height - 8))
                .background(isSelected ? BilineTheme.warmGold.opacity(0.16) : (hasWarn ? BilineTheme.red.opacity(0.14) : BilineTheme.cardBg))
                .overlay(
                    RoundedRectangle(cornerRadius: 6)
                        .stroke(isSelected ? BilineTheme.warmGold : (hasWarn ? BilineTheme.red : BilineTheme.border), lineWidth: isSelected ? 1.5 : 1)
                )
                .clipShape(RoundedRectangle(cornerRadius: 6))
                .offset(x: x, y: 4)
            }
        }
        .clipped()
    }

    private func trimGesture(for cue: SubtitleCue, edge: DragEdge) -> some Gesture {
        DragGesture(minimumDistance: 2)
            .onChanged { value in
                if draggingCueId != cue.id {
                    draggingCueId = cue.id
                    dragEdge = edge
                    dragInitialMs = (edge == .start) ? cue.startMs : cue.endMs
                    state.selectedCueId = cue.id
                }
                let deltaMs = Int((Double(value.translation.width) / Double(pixelsPerSecond) * 1000.0).rounded())
                var targetMs = max(0, dragInitialMs + deltaMs)
                if state.magneticSnapEnabled, let regions = state.waveform?.speechRegionsMs {
                    let candidates = (edge == .start) ? regions.map(\.0) : regions.map(\.1)
                    if let snap = candidates.min(by: { abs($0 - targetMs) < abs($1 - targetMs) }), abs(snap - targetMs) <= 160 {
                        targetMs = snap
                    }
                }
                var copy = cue
                if edge == .start {
                    copy.startMs = max(0, min(copy.endMs - 200, targetMs))
                } else {
                    copy.endMs = max(copy.startMs + 1, min(state.mediaDurationMs, max(copy.startMs + 200, targetMs)))
                }
                state.updateCue(copy, persist: false)
            }
            .onEnded { _ in
                draggingCueId = nil
                dragEdge = nil
                state.fixAllOverlaps()
            }
    }
}
