import SwiftUI
import AppKit
import AVFoundation
import BilineCore

/// CoreText uses the exact PostScript face when available. Changing only the
/// weight number would silently leave the chosen face unchanged. Resolve both
/// fields together, only when the user actually edits one of the two menus.
struct StyleTypeface: Identifiable, Sendable {
    let id: String
    let faces: [Int: String]

    static let chinese: [Self] = [
        .init(id: "苹方", faces: [400: "PingFangSC-Regular", 500: "PingFangSC-Medium", 600: "PingFangSC-Semibold"]),
        .init(id: "冬青黑体", faces: [400: "HiraginoSansGB-W3", 700: "HiraginoSansGB-W6"]),
        .init(id: "华文宋体", faces: [400: "STSongti-SC-Regular", 700: "STSongti-SC-Bold"]),
        .init(id: "华文黑体", faces: [400: "STHeitiSC-Light", 600: "STHeitiSC-Medium"]),
        .init(id: "楷体", faces: [400: "STKaitiSC-Regular", 700: "STKaitiSC-Bold"]),
    ]
    static let original: [Self] = [
        .init(id: "SF Pro", faces: [400: "SFProText-Regular", 500: "SFProText-Medium",
                                     600: "SFProText-Semibold", 700: "SFProText-Bold"]),
        .init(id: "Helvetica Neue", faces: [400: "HelveticaNeue", 500: "HelveticaNeue-Medium",
                                             700: "HelveticaNeue-Bold"]),
        .init(id: "Avenir Next", faces: [400: "AvenirNext-Regular", 500: "AvenirNext-Medium",
                                          600: "AvenirNext-DemiBold", 700: "AvenirNext-Bold"]),
        .init(id: "Georgia", faces: [400: "Georgia", 700: "Georgia-Bold"]),
        .init(id: "Futura", faces: [500: "Futura-Medium", 700: "Futura-Bold"]),
    ]

    /// All font families installed on this Mac (via AppKit NSFontManager), excluding private dot-prefixed families.
    static let installedMacFamilies: [String] = {
        NSFontManager.shared.availableFontFamilies
            .filter { !$0.hasPrefix(".") && !$0.isEmpty }
            .sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
    }()

    static func displayName(for fontName: String, curated: [Self]) -> String {
        if let matched = curated.first(where: { $0.contains(fontName) }) {
            return matched.id
        }
        return fontName
    }

    var availableWeights: [Int] { faces.keys.sorted() }
    func contains(_ name: String) -> Bool { faces.values.contains(name) }
    func weight(for track: TrackStyle) -> Int {
        if NSFont(name: track.fontName, size: 12) == nil, faces[track.fontWeight] != nil {
            return track.fontWeight
        }
        return faces.first(where: { $0.value == track.fontName })?.key ?? track.fontWeight
    }

    func applying(to track: TrackStyle, weight: Int) -> TrackStyle {
        let proposed = min(700, max(400, weight))
        guard let selected = availableWeights.min(by: { abs($0 - proposed) < abs($1 - proposed) }),
              let name = faces[selected] else { return track }
        var result = track
        result.fontName = name
        result.fontWeight = selected
        return result
    }

    static func weightLabel(_ value: Int) -> String {
        switch value {
        case 400: return "常规"
        case 500: return "中等"
        case 600: return "半粗"
        case 700: return "粗体"
        default: return String(value)
        }
    }
}

/// The normal picture, cinema view and the style inspector share one raster per
/// text/style combination. The playhead can move without rerasterizing a cue.
@MainActor
final class StyleImageCache {
    private struct Key: Equatable {
        let project: UUID
        let canvas: CGSize
        let text: String
        let source: String
        let preset: SubtitleStylePreset
        let mode: SubtitleExportMode
        let verticalOffsetAt1080p: Double?
    }
    private var entries: [(Key, StylePreviewImage?)] = []

    func reset() { entries.removeAll(keepingCapacity: true) }

    func image(_ cue: SubtitleCue?, input: WidthInputs) -> StylePreviewImage? {
        guard let cue else { return nil }
        let key = Key(
            project: input.projectID,
            canvas: input.canvas,
            text: cue.targetText,
            source: cue.sourceText,
            preset: input.preset,
            mode: input.mode,
            verticalOffsetAt1080p: cue.verticalOffsetAt1080p
        )
        if let hit = entries.first(where: { $0.0 == key }) { return hit.1 }
        let result = StylePreviewImage.render(cue, input: input)
        if entries.count == 2 { entries.removeFirst() }
        entries.append((key, result))
        return result
    }
}

extension AppState {
    var stylePreviewInput: WidthInputs? {
        activeProject.map { WidthInputs(project: $0, cues: [], mode: .bilingual, media: inspection) }
    }

    var videoPreviewAspect: CGFloat {
        guard let canvas = stylePreviewInput?.canvas else { return 16.0 / 9.0 }
        return canvas.width / canvas.height
    }

    var currentSubtitleImage: StylePreviewImage? {
        guard let input = stylePreviewInput else { return nil }
        return styleImages.image(activeCueAtPlayhead, input: input)
    }
}

enum StyleZoom: String, CaseIterable, Identifiable {
    case captions = "字幕区特写"
    case picture = "适应"
    case actual = "100%"
    case double = "200%"
    var id: Self { self }
}

struct StyleViewport {
    let picture: CGRect
    let scale: CGFloat

    /// Use a fixed field of view while changing font size. Fitting the width
    /// of the current text here would visually cancel a font-size change.
    init(canvas: CGSize, view: CGSize, centerX: CGFloat? = nil, centerY: CGFloat, zoom: StyleZoom,
         displayScale: CGFloat, pan: CGSize = .zero) {
        let vw = max(1, view.width), vh = max(1, view.height)
        let width = max(1, canvas.width), height = max(1, canvas.height)
        let factor: CGFloat
        switch zoom {
        case .picture: factor = min(vw / width, vh / height)
        case .captions:
            let reference = min(width, height)
            factor = min(vw / min(width, reference * 1.25), vh / (reference * 0.185))
        case .actual: factor = 1 / max(1,displayScale)
        case .double: factor = 2 / max(1,displayScale)
        }
        func origin(_ available: CGFloat, _ length: CGFloat, _ center: CGFloat, _ drag: CGFloat) -> CGFloat {
            guard length > available else { return (available - length) / 2 }
            return min(0, max(available - length, available / 2 - center * factor + drag))
        }
        let x = origin(vw, width * factor, centerX ?? width / 2, pan.width)
        let y = origin(vh, height * factor, centerY, pan.height)
        scale = factor
        picture = CGRect(x: x, y: y, width: width * factor, height: height * factor)
    }
}

struct StyleFrameRequest: Equatable, Sendable {
    let project: UUID
    let file: URL
    let stamp: MediaStamp
    let timeMs: Int

    /// Only the background is sampled. This does not seek, play audio, or
    /// install a second player on the live playback item.
    func read() async throws -> CGImage {
        try Task.checkCancellation()
        guard file.isFileURL else { throw CocoaError(.fileReadUnsupportedScheme) }
        let generator = AVAssetImageGenerator(asset: AVURLAsset(url: file))
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 1920, height: 1920)
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero
        let time = CMTime(value: CMTimeValue(timeMs), timescale: 1000)
        let result = try await generator.image(at: time)
        try Task.checkCancellation()
        return result.image
    }
}

struct StylePreviewSubject {
    static let example = SubtitleCue(index: 0, startMs: 0, endMs: 2_000,
                                     sourceText: "Bilingual subtitles", targetText: "双语字幕示例")
    let cue: SubtitleCue
    let label: String
    let request: StyleFrameRequest?
    let sourceLabel: String

    @MainActor
    init(state: AppState, sample: Bool) {
        let now = state.currentTimeMs
        let timed = state.activeCueAtPlayhead
        let chosen = sample ? nil : (timed ?? state.selectedCue ?? state.cues.first)
        cue = chosen ?? Self.example
        label = chosen.map { timed == nil ? "选中 #\($0.index)" : "当前 #\($0.index)" } ?? "示例文字"
        let backdrop = state.previewBackdrop
        if backdrop == "video", let project = state.activeProject,
           let file = project.videoPath, let media = state.inspection, media.videoIssue == nil {
            // While playing, keep one representative frame per cue. On pause
            // or scrub, read the exact playhead frame instead.
            let time = state.isPlaying
                ? (timed.map { $0.startMs + ($0.endMs - $0.startMs) / 2 } ?? (now / 1000) * 1000)
                : now
            request = StyleFrameRequest(project: project.id, file: URL(fileURLWithPath: file),
                                        stamp: media.stamp, timeMs: max(0, time))
            sourceLabel = state.isPlaying ? (timed == nil ? "参考帧" : "句中帧") : "当前帧"
        } else {
            request = nil
            switch backdrop {
            case "bright": sourceLabel = "白底"
            case "golden": sourceLabel = "暖金"
            case "dark": sourceLabel = "暗场"
            default: sourceLabel = "示意背景"
            }
        }
    }
}

@MainActor
final class StylePreviewOptions: ObservableObject {
    @Published var zoom = StyleZoom.picture
    @Published var sample = false
}

private final class SubtitlePreviewPanel: NSPanel {
    override var canBecomeMain: Bool { false }
    override var canBecomeKey: Bool { false }
}

@MainActor
final class StylePreviewWindow: NSObject, ObservableObject, NSWindowDelegate {
    let options = StylePreviewOptions()
    @Published private(set) var detached = false
    private(set) var panel: NSPanel?
    private weak var ownerWindow: NSWindow?

    static func placement(parent: CGRect, screen: CGRect) -> CGRect {
        let w = min(screen.width, max(440, min(880, parent.width - 390)))
        let h = min(screen.height, max(260, min(420, parent.height * 0.38)))
        let x = min(screen.maxX - w, max(screen.minX, parent.minX + 32))
        let y = min(screen.maxY - h, max(screen.minY, parent.midY - h / 2))
        return CGRect(x: x, y: y, width: w, height: h)
    }

    func detach(from owner: NSWindow, state: AppState) {
        guard panel == nil, owner.attachedSheet == nil else { return }
        let screen = owner.screen?.visibleFrame ?? owner.frame
        let frame = Self.placement(parent: owner.frame, screen: screen)
        let window = SubtitlePreviewPanel(contentRect: frame,
            styleMask: [.titled, .closable, .resizable, .utilityWindow, .nonactivatingPanel],
            backing: .buffered, defer: true)
        window.title = "字幕实时预览"
        window.isReleasedWhenClosed = false
        window.hidesOnDeactivate = true
        window.becomesKeyOnlyIfNeeded = true
        window.isExcludedFromWindowsMenu = true
        window.level = .normal
        window.collectionBehavior = [.fullScreenAuxiliary]
        let host = NSHostingView(rootView: StylePreviewSurface(state: state, options: options,
            detached: true, togglePanel: { [weak self] in self?.close() }))
        host.sizingOptions = []
        window.contentView = host
        window.contentMinSize = NSSize(width: 390, height: 170)
        window.setFrame(frame, display: false)
        window.delegate = self
        panel = window
        detached = true
        ownerWindow = owner
        NotificationCenter.default.addObserver(self, selector: #selector(ownerWillClose(_:)),
                                               name: NSWindow.willCloseNotification, object: owner)
        owner.addChildWindow(window, ordered: .above)
        if owner.isVisible { window.orderFront(nil) }
    }

    @objc private func ownerWillClose(_ note: Notification) {
        guard let owner = note.object as? NSWindow, owner === ownerWindow else { return }
        close()
    }

    func toggle(for state: AppState) {
        if panel != nil { close(); return }
        guard let owner = state.workspaceHost?.window else { return }
        detach(from: owner, state: state)
    }

    func close() {
        guard let window = panel else { return }
        releasePanel(window)
        window.close()
    }

    func windowWillClose(_ notification: Notification) {
        guard let window = notification.object as? NSPanel, window === panel else { return }
        releasePanel(window)
    }

    private func releasePanel(_ window: NSPanel) {
        NotificationCenter.default.removeObserver(self, name: NSWindow.willCloseNotification, object: ownerWindow)
        ownerWindow = nil
        window.delegate = nil
        window.parent?.removeChildWindow(window)
        window.contentView = nil
        panel = nil
        detached = false
    }
}

/// Project the same transparent CoreText band over the live player and the
/// inspection frame. There is no extra wrapping or minimum display font.
struct CaptionImageLayer: View {
    let caption: StylePreviewImage

    var body: some View {
        GeometryReader { geo in
            let sx = geo.size.width / caption.canvas.width
            let sy = geo.size.height / caption.canvas.height
            Image(decorative: caption.image, scale: 1)
                .resizable()
                .interpolation(.high)
                .frame(width: caption.band.width * sx, height: caption.band.height * sy)
                .position(x: caption.band.midX * sx, y: caption.band.midY * sy)
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

struct StudioBackdrop: View {
    let key: String

    var body: some View {
        switch key {
        case "bright":
            LinearGradient(colors: [Color(hex: "#DED6C8"), Color(hex: "#B8AEA0")],
                           startPoint: .topLeading, endPoint: .bottomTrailing)
        case "golden":
            LinearGradient(colors: [Color(hex: "#4B331F"), Color(hex: "#211914")],
                           startPoint: .topLeading, endPoint: .bottomTrailing)
        default:
            LinearGradient(colors: [Color(hex: "#1C232D"), Color(hex: "#27211B"), Color(hex: "#151417")],
                           startPoint: .topLeading, endPoint: .bottomTrailing)
                .overlay(RadialGradient(colors: [Color(hex: "#F6C95E").opacity(0.24), Color.clear],
                                        center: .init(x: 0.72, y: 0.3), startRadius: 8, endRadius: 180))
        }
    }
}

struct StylePreviewSurface: View {
    @ObservedObject var state: AppState
    @ObservedObject var options: StylePreviewOptions
    let detached: Bool
    let togglePanel: () -> Void

    @State private var backgroundFrame: (key: StyleFrameRequest, image: CGImage)?
    @State private var failedFrame: StyleFrameRequest?

    var body: some View {
        let subject = StylePreviewSubject(state: state, sample: options.sample)
        if let input = state.stylePreviewInput {
            let caption = state.styleImages.image(subject.cue, input: input)
            VStack(spacing: 0) {
                header
                MonitorCanvas(input: input, image: caption, zoom: options.zoom, cueID: subject.cue.id,
                              safe: state.showSafeZone) {
                    if let frame = backgroundFrame, frame.key == subject.request {
                        Image(decorative: frame.image, scale: 1).resizable().interpolation(.high)
                    } else {
                        StudioBackdrop(key: state.previewBackdrop)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                footer(subject, caption)
            }
            .background(BilineTheme.panelBg)
            .task(id: subject.request) {
                let request = subject.request
                guard let request else {
                    backgroundFrame = nil
                    failedFrame = nil
                    return
                }
                guard backgroundFrame?.key != request else { return }
                do {
                    try await Task.sleep(nanoseconds: 45_000_000)
                    let frame = try await request.read()
                    try Task.checkCancellation()
                    backgroundFrame = (request, frame)
                    failedFrame = nil
                } catch {
                    guard !Task.isCancelled else { return }
                    failedFrame = request
                }
            }
            .onChange(of: input.projectID) { _, _ in options.sample = false }
        }
    }

    private var header: some View {
        HStack(spacing: 7) {
            HStack(spacing: 5) {
                Image(systemName: "text.viewfinder").foregroundStyle(BilineTheme.warmGold)
                Text("实时预览").font(.system(size: 12, weight: .semibold))
            }
            .foregroundStyle(BilineTheme.paperWhite)
            .fixedSize()
            Spacer(minLength: 0)
            Picker("预览倍率", selection: $options.zoom) {
                ForEach(StyleZoom.allCases) { zoom in Text(zoom.rawValue).tag(zoom) }
            }
            .labelsHidden()
            .pickerStyle(.segmented)
            .controlSize(.small)
            .frame(maxWidth: 224)
            .help("100% 按输出像素显示，200% 放大两倍。拖动画面可平移，双击复位。")
            Button(action: togglePanel) {
                Label(detached ? "收回" : "弹出",
                      systemImage: detached ? "arrow.down.right.and.arrow.up.left" : "macwindow.on.rectangle")
                    .font(.system(size: 11, weight: .medium))
                    .fixedSize()
            }
            .controlSize(.small)
            .focusEffectDisabled()
            .help(detached ? "收回至中央监视器" : "在独立浮窗中查看，仍可拖动右侧滑杆")
        }
        .padding(.horizontal, 10)
        .frame(height: 35)
    }

    private func footer(_ subject: StylePreviewSubject, _ image: StylePreviewImage?) -> some View {
        HStack(spacing: 7) {
            Button {
                options.sample.toggle()
            } label: {
                Text(options.sample ? "回到字幕" : "样字")
                    .foregroundStyle(BilineTheme.warmGold)
            }
            .buttonStyle(.plain)
            .help("切换中英样字，不会改动字幕或时间轴")
            Text(subject.label)
            ViewThatFits(in: .horizontal) {
                Text(sourceLabel(subject)).foregroundStyle(BilineTheme.textMuted)
                EmptyView()
            }
            Spacer(minLength: 0)
            if let image {
                if image.overflows {
                    Text("超安全区").foregroundStyle(BilineTheme.red)
                } else if image.wasReduced {
                    Text("已缩小").foregroundStyle(BilineTheme.warmGold)
                }
                ForEach(image.tracks, id: \.isChinese) { line in
                    Text("\(line.isChinese ? "中" : "原") \(String(format: "%.1f", line.fontSize)) px")
                        .monospacedDigit()
                }
            }
        }
        .font(.system(size: 10.5, weight: .medium))
        .foregroundStyle(BilineTheme.textSecondary)
        .lineLimit(1)
        .padding(.horizontal, 10)
        .frame(height: 26)
        .help("这里显示按成片分辨率换算、自动缩小后的排版字号。预览倍率不改变成片。")
    }

    private func sourceLabel(_ subject: StylePreviewSubject) -> String {
        guard let request = subject.request else { return subject.sourceLabel }
        if backgroundFrame?.key == request { return subject.sourceLabel }
        return failedFrame == request ? "示意背景" : "取帧中"
    }
}
