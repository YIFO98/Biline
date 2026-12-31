import SwiftUI
import AppKit
import BilineCore

/// The main monitor alone owns the live player layer. The optional panel
/// samples a local frame but shares the same zoom, style and subtitle pixels.
struct EditMonitor: View {
    @ObservedObject var state: AppState
    @ObservedObject var preview: StylePreviewWindow
    @ObservedObject var options: StylePreviewOptions

    var body: some View {
        VStack(spacing: 0) {
            if let input = state.stylePreviewInput {
                let active = state.activeCueAtPlayhead
                let cue = options.sample ? StylePreviewSubject.example : active
                let image = state.styleImages.image(cue, input: input)
                MonitorHeader(state: state, preview: preview, options: options, input: input,
                              cue: active, image: image)
                    .frame(height: 32)
                MonitorCanvas(input: input, image: image, zoom: options.zoom, cueID: cue?.id,
                              safe: state.showSafeZone, onPlay: { state.togglePlayPause() }) {
                    if state.activeProject?.videoPath != nil && state.previewBackdrop == "video" {
                        CleanVideoLayerView(player: state.player)
                    } else {
                        StudioBackdrop(key: state.previewBackdrop)
                    }
                }
                .overlay(alignment: .topLeading) {
                    if options.sample {
                        Text("样字 · 仅预览")
                            .font(.system(size: 10.5, weight: .medium))
                            .foregroundStyle(BilineTheme.cinemaText)
                            .padding(.horizontal, 8).padding(.vertical, 4)
                            .background(BilineTheme.cinemaHUD.opacity(0.85), in: Capsule())
                            .padding(10).allowsHitTesting(false)
                    }
                }
                MonitorTransport(state: state).frame(height: 36)
            } else {
                VStack(spacing: 14) {
                    Image(systemName: "film.stack")
                        .font(.system(size: 38, weight: .light))
                        .foregroundStyle(BilineTheme.warmGold.opacity(0.92))
                    Text("导入视频或字幕")
                        .font(.system(size: 18, weight: .bold))
                        .foregroundStyle(BilineTheme.cinemaText)
                    Text("拖入多条视频时自动加入批量队列。")
                        .font(.system(size: 13))
                        .foregroundStyle(BilineTheme.cinemaText.opacity(0.68))
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: 400)

                    Button {
                        state.showImportSheet = true
                    } label: {
                        Label("选择文件…", systemImage: "plus.circle.fill")
                            .font(.system(size: 13.5, weight: .semibold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 18)
                            .padding(.vertical, 9)
                            .background(
                                LinearGradient(
                                    colors: [BilineTheme.warmGold, BilineTheme.warmGoldDim],
                                    startPoint: .top,
                                    endPoint: .bottom
                                ),
                                in: RoundedRectangle(cornerRadius: 9, style: .continuous)
                            )
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("导入视频 / 字幕开始制作…")
                    .focusEffectDisabled()
                    .padding(.top, 2)

                    Button {
                        state.restoreWelcomeSampleProject()
                    } label: {
                        Text("恢复示例工程")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(BilineTheme.cinemaText.opacity(0.54))
                            .padding(.horizontal, 10)
                            .padding(.vertical, 4)
                    }
                    .buttonStyle(.plain)
                    .focusEffectDisabled()
                    .help("打开内置双语示例，不重复创建")
                }
                .padding(24)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .background(BilineTheme.cinemaFrame)
        .background(StudioFocusRegion(focus: state.studioFocus))
        .clipped()
        .focusEffectDisabled()
    }
}

struct MonitorCanvas<Backdrop: View>: View {
    let input: WidthInputs
    let image: StylePreviewImage?
    let zoom: StyleZoom
    let cueID: UUID?
    let safe: Bool
    var onPlay: (() -> Void)? = nil
    @ViewBuilder var backdrop: () -> Backdrop

    @Environment(\.displayScale) private var displayScale
    @State private var pan = CGSize.zero
    @State private var focusX: CGFloat?
    @GestureState private var translation = CGSize.zero

    private func viewport(_ size: CGSize, adding delta: CGSize) -> StyleViewport {
        StyleViewport(canvas: input.canvas, view: size, centerX: focusX ?? image?.centerX,
                      centerY: image?.centerY ?? input.canvas.height * 0.8,
                      zoom: zoom, displayScale: displayScale,
                      pan: CGSize(width: pan.width + delta.width, height: pan.height + delta.height))
    }

    var body: some View {
        GeometryReader { geo in
            let view = geo.size
            let vp = viewport(view, adding: translation)
            ZStack(alignment: .topLeading) {
                BilineTheme.cinemaFrame
                ZStack {
                    backdrop()
                    LiveSubtitleOverlayView(caption: image, showSafeZone: safe, sideInset: input.placement.margin / input.canvas.width)
                }
                .frame(width: vp.picture.width, height: vp.picture.height)
                .clipped()
                .offset(x: vp.picture.minX, y: vp.picture.minY)
            }
            .frame(width: view.width, height: view.height, alignment: .topLeading)
            .clipped()
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 3)
                .updating($translation) { gesture, shift, _ in shift = gesture.translation }
                .onEnded { gesture in
                    let target = viewport(view, adding: gesture.translation)
                    let anchor = image?.centerY ?? input.canvas.height * 0.8
                    let horizontal = focusX ?? image?.centerX ?? input.canvas.width/2
                    pan = CGSize(width: target.picture.width > view.width
                                    ? target.picture.minX + horizontal * target.scale - view.width/2 : 0,
                                 height: target.picture.height > view.height
                                    ? target.picture.minY + anchor * target.scale - view.height/2 : 0)
                })
            .simultaneousGesture(TapGesture(count: 2).exclusively(before: TapGesture(count: 1))
                .onEnded { gesture in
                    switch gesture {
                    case .first: resetView()
                    case .second: onPlay?()
                    }
                })
            .help("拖动平移，双击复位，按 P 放大")
            .onChange(of: view) { _,_ in resetView() }
        }
        .onAppear { resetView() }
        .onChange(of: zoom) { _,_ in resetView() }
        .onChange(of: cueID) { _,_ in resetView() }
        .onChange(of: input.projectID) { _,_ in resetView() }
        .onChange(of: input.preset.horizontalAlignment) { _,_ in resetView() }
    }

    private func resetView() {
        // Keep the crop stationary during an X drag so movement remains visible.
        focusX = image?.centerX
        pan = .zero
    }
}

private struct MonitorHeader: View {
    @ObservedObject var state: AppState
    @ObservedObject var preview: StylePreviewWindow
    @ObservedObject var options: StylePreviewOptions
    let input: WidthInputs
    let cue: SubtitleCue?
    let image: StylePreviewImage?

    private var label: String {
        if options.sample { return "样字" }
        if let cue { return "当前 #\(cue.index)" }
        if let selected = state.selectedCue { return "空隙 · 选中 #\(selected.index)" }
        return "无字幕"
    }

    private var sizes: String {
        image?.tracks.map { line in
            (line.isChinese ? "中 " : "原 ") + String(format: "%.1f px", line.fontSize)
        }.joined(separator: " · ") ?? ""
    }

    var body: some View {
        GeometryReader { geo in
            let narrow = geo.size.width < 600
            let tiny = geo.size.width < 390
            HStack(spacing: tiny ? 3 : 8) {
                HStack(spacing: 6) {
                    Text(narrow && !options.sample ? (cue.map { "#\($0.index)" } ?? "空隙") : label)
                        .foregroundStyle(Color(hex: "#FFD377"))
                        .fontWeight(.medium)
                    if input.placement.offset != 0 {
                        Text(String(format: "X %+.0f", input.placement.offset))
                            .monospacedDigit()
                            .opacity(0.75)
                    }
                    if let image, image.overflows || image.wasReduced {
                        let warning = image.overflows
                        HStack(spacing: 3) {
                            Image(systemName: warning ? "exclamationmark.triangle.fill" : "arrow.down.right.and.arrow.up.left")
                            if !narrow { Text(warning ? "超安全区" : "已缩小") }
                        }
                        .foregroundStyle(Color(hex: warning ? "#FF8D83" : "#FFCE74"))
                    }
                }
                .lineLimit(1).minimumScaleFactor(0.85)
                .help("\(input.width)×\(input.height) · \(label)\(sizes.isEmpty ? "" : " · \(sizes)")")
                Spacer(minLength: 0)

                // Calm 3 Primary Monitor Controls + Overflow `⋯` Menu for Pro Zoom / Sample / Detached Float
                HStack(spacing: 1) {
                    ForEach([StyleZoom.picture, .captions]) { zoom in
                        Button { options.zoom = zoom } label: {
                            Text(zoom == .captions ? "特写" : "适应")
                                .fixedSize()
                                .padding(.horizontal, 7)
                                .frame(height: 21)
                                .background(options.zoom == zoom ? Color(hex: "#94571F") : .clear,
                                            in: RoundedRectangle(cornerRadius: 4))
                        }
                        .accessibilityLabel(zoom.rawValue)
                        .help(zoom == .captions ? "放大字幕区域，双击复位" : "显示完整画面")
                    }
                }
                .padding(1)
                .background(.white.opacity(0.085), in: RoundedRectangle(cornerRadius: 5))

                tool("安全线", "rectangle.dashed", active: state.showSafeZone, text: !narrow,
                     tip: "字幕安全线仅供预览，不会烧进成片") { state.showSafeZone.toggle() }

                tool("放大 P", "arrow.up.left.and.arrow.down.right", text: !tiny) { state.toggleCinemaPreview() }

                Menu {
                    Section("查看倍率") {
                        ForEach(StyleZoom.allCases) { zoom in
                            Button {
                                options.zoom = zoom
                            } label: {
                                HStack {
                                    Text(zoom.rawValue)
                                    if options.zoom == zoom { Image(systemName: "checkmark") }
                                }
                            }
                        }
                    }
                    Divider()
                    Button {
                        options.sample.toggle()
                    } label: {
                        HStack {
                            Text("样字预览")
                            if options.sample { Image(systemName: "checkmark") }
                        }
                    }
                    .accessibilityLabel("样字预览（空隙时看效果）")
                    Button {
                        preview.toggle(for: state)
                    } label: {
                        Label(preview.detached ? "收回浮窗" : "弹出预览浮窗", systemImage: "macwindow.on.rectangle")
                    }
                    .accessibilityLabel(preview.detached ? "收回独立浮窗" : "弹出独立预览浮窗")
                } label: {
                    Image(systemName: "ellipsis")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle((options.zoom == .actual || options.zoom == .double || options.sample || preview.detached) ? Color(hex: "#FFCD71") : BilineTheme.cinemaText)
                        .frame(width: 24, height: 22)
                        .background(.white.opacity(0.085), in: RoundedRectangle(cornerRadius: 5))
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .help("查看倍率、样字和浮窗")
            }
            .buttonStyle(.plain)
            .font(.system(size: narrow ? 10 : 11))
            .foregroundStyle(BilineTheme.cinemaText)
            .padding(.horizontal, tiny ? 5 : 10)
            .frame(width: geo.size.width, height: 32)
        }
        .background(Color(hex: "#2A2522"))
    }

    private func tool(_ title: String, _ symbol: String, active: Bool = false,
                      text: Bool, tip: String? = nil, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 4) {
                Image(systemName: symbol)
                if text { Text(title) }
            }
            .fixedSize()
            .foregroundStyle(active ? Color(hex: "#FFCD71") : BilineTheme.cinemaText)
            .frame(minWidth: 22, minHeight: 22)
            .contentShape(Rectangle())
        }
        .help(tip ?? title).accessibilityLabel(title)
    }
}

private struct MonitorTransport: View {
    @ObservedObject var state: AppState

    var body: some View {
        GeometryReader { geo in
            let compact = geo.size.width < 590
            let narrow = geo.size.width < 425
            VStack(spacing: 1) {
                Slider(value: Binding(get: { Double(state.currentTimeMs) },
                                      set: { state.seek(toMs: Int($0.rounded())) }),
                       in: 0...Double(max(1000, state.mediaDurationMs)))
                    .controlSize(.mini).tint(Color(hex: "#E7AB59"))
                    .frame(height: 10).accessibilityLabel("视频进度")
                HStack(spacing: narrow ? 3 : 6) {
                    Text(PacificTime.formatTimecode(ms: state.currentTimeMs))
                        .foregroundStyle(Color(hex: "#FFCD71"))
                    if !compact {
                        Text("/ \(PacificTime.formatTimecode(ms: state.mediaDurationMs))")
                            .opacity(0.7)
                    }
                    Spacer(minLength: 1)
                    button("backward.fill","倒放或减速 (J)") { state.shuttle(delta: -1) }
                    button(state.isPlaying ? "pause.fill" : "play.fill","播放或暂停 (Space)") { state.togglePlayPause() }
                    button("forward.fill","快进 (L)") { state.shuttle(delta: 1) }
                    button("backward.frame","上一帧 (←)") { state.stepFrame(forward: false) }
                    button("forward.frame","下一帧 (→)") { state.stepFrame(forward: true) }
                    button("repeat","循环当前句", active: state.loopActiveCue) { state.loopActiveCue.toggle() }
                    Spacer(minLength: 1)
                    button(state.isMuted || state.volume <= 0.01 ? "speaker.slash.fill" : "speaker.wave.2.fill",
                           "静音或取消静音") { state.toggleMute() }
                    if !narrow {
                        Slider(value: Binding(get: { state.isMuted ? 0 : Double(state.volume) },
                                              set: { state.setVolume(Float($0)) }), in: 0...1)
                            .controlSize(.mini).tint(Color(hex: "#E7AB59"))
                            .frame(width: compact ? 48 : 82).accessibilityLabel("音量")
                    }
                }
                .monospacedDigit()
                .frame(height: 22)
            }
            .font(.system(size: 11, weight: .medium))
            .lineLimit(1)
            .foregroundStyle(BilineTheme.cinemaText)
            .padding(.horizontal, 9)
            .frame(width: geo.size.width, height: 36)
        }
        .background(Color(hex: "#2A2522"))
    }

    private func button(_ icon: String, _ title: String, active: Bool = false,
                        action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon)
                .foregroundStyle(active ? Color(hex: "#FFCD71") : BilineTheme.cinemaText)
                .frame(width: 24, height: 21)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(title).accessibilityLabel(title)
    }
}
