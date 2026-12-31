import BilineCore
import SwiftUI

@MainActor
final class ExportWidthReview: ObservableObject {
    @Published private(set) var audit: WidthAudit?
    @Published private(set) var choices: [UUID:WidthChoice] = [:]
    @Published private(set) var delivery: WidthDelivery?
    @Published private(set) var failed = false
    private var generation = UUID()

    private static func hasCompatibleWidthLayout(_ a: SubtitleStylePreset, _ b: SubtitleStylePreset) -> Bool {
        a.chineseTop == b.chineseTop
            && a.originalBottom == b.originalBottom
            && a.sideMarginRatio == b.sideMarginRatio
            && a.punctuationStyle == b.punctuationStyle
            && a.swapTrackOrder == b.swapTrackOrder
            && a.horizontalAlignment == b.horizontalAlignment
    }

    func scan(_ input: WidthInputs?) async {
        if let input, input == audit?.input { return }
        let previousInput = audit?.input
        let previousChoices = choices
        let current = UUID()
        generation = current
        audit = nil
        delivery = nil
        choices = [:]
        failed = false
        guard let input else { return }
        do {
            let result = try await input.scan()
            guard current == generation, !Task.isCancelled else { return }
            var retainedChoices: [UUID: WidthChoice] = [:]
            if let prev = previousInput,
               prev.projectID == input.projectID,
               prev.canvas == input.canvas,
               prev.mode == input.mode,
               prev.burnsVideo == input.burnsVideo,
               Self.hasCompatibleWidthLayout(prev.preset, input.preset),
               !previousChoices.isEmpty {
                let prevCuesById = Dictionary(uniqueKeysWithValues: prev.cues.map { ($0.id, $0) })
                for entry in result.entries {
                    if let chosen = previousChoices[entry.id],
                       let oldCue = prevCuesById[entry.id],
                       oldCue.sourceText == entry.cue.sourceText,
                       oldCue.targetText == entry.cue.targetText,
                       oldCue.startMs == entry.cue.startMs,
                       oldCue.endMs == entry.cue.endMs,
                       oldCue.isLocked == entry.cue.isLocked,
                       entry.mayApply(chosen) {
                        retainedChoices[entry.id] = chosen
                    }
                }
            }
            choices = retainedChoices
            delivery = result.delivery(choices: retainedChoices)
            audit = result
        } catch is CancellationError {
        } catch {
            if generation == current { failed = true }
        }
    }

    func accept(_ choice: WidthChoice, for entry: WidthEntry) {
        guard let audit, let current = audit.entries.first(where: { $0.id == entry.id }),
              current.cue == entry.cue, current.mayApply(choice) else { return }
        choices[entry.id] = choice == .original ? nil : choice
        delivery = audit.delivery(choices:choices)
    }

    func reviewed(_ input: WidthInputs?) -> WidthDelivery? {
        guard let audit, audit.input == input else { return nil }
        return delivery
    }
}

extension TaskLifecycleGuards.SubtitleDelivery {
    var widthCheckTitle: String { "整片宽度预检 · \(entryCount) 句 · \(visibleLineCount) 行" }
    var subtitleButtonTitle: String { "立即导出字幕（\(entryCount) 句 · $0）" }
    var savePanelSummary: String { "\(displayTrackLabel) · \(entryCount) 句" }
}

struct WidthCheckRow: View {
    @ObservedObject var review: ExportWidthReview
    let selection: TaskLifecycleGuards.SubtitleDelivery
    @State private var showingDetails = false

    var body: some View {
        HStack(spacing:10) {
            if let audit = review.audit, let plan = review.delivery {
                let needsAttention = plan.remaining > 0 || selection.cues.isEmpty
                Image(systemName: needsAttention ? "exclamationmark.triangle" : "checkmark.circle")
                    .foregroundStyle(needsAttention ? BilineTheme.warmGold : BilineTheme.teal)
                VStack(alignment:.leading,spacing:3) {
                    Text(selection.widthCheckTitle)
                        .font(.system(size:12,weight:.medium))
                    Text(detail(audit,plan))
                        .font(.system(size:11)).foregroundStyle(.secondary)
                }
                Spacer()
                if !audit.entries.isEmpty {
                    Button("逐句预览") { showingDetails = true }.controlSize(.small)
                }
            } else if review.failed {
                Text("预检失败，请重新打开导出页。").foregroundStyle(BilineTheme.red)
            } else {
                ProgressView().controlSize(.small)
                Text("正在按画幅逐句测量…").foregroundStyle(.secondary)
                Spacer()
            }
        }
        .padding(10)
        .background(BilineTheme.cardBg,in:RoundedRectangle(cornerRadius:9))
        .sheet(isPresented:$showingDetails) {
            if let audit = review.audit {
                WidthReviewSheet(review:review,audit:audit)
            }
        }
        .onChange(of:review.audit?.input) { _,_ in showingDetails = false }
    }

    private func detail(_ audit: WidthAudit,_ plan: WidthDelivery) -> String {
        if selection.cues.isEmpty { return "本次没有可导出的字幕" }
        if audit.entries.isEmpty { return "按烧录排版检查，字幕均在安全区内" }
        let done = plan.fitIDs.count+plan.splitCount
        let reason = audit.input.placement.offset == 0 ? "原字号超宽" : "宽度或位置越界"
        return "\(reason) \(audit.entries.count) 句 · 已选 \(done) 处 · 仍越界 \(plan.remaining) 句"
    }
}

struct WidthReviewSheet: View {
    @ObservedObject var review: ExportWidthReview
    let audit: WidthAudit
    @Environment(\.dismiss) private var dismiss
    @State private var selected = 0
    @State private var proposed = WidthChoice.original
    @State private var part = 0
    @State private var magnified = true
    @State private var preview: WidthPreview?
    @State private var unavailable = false
    private var current: WidthEntry { audit.entries[selected] }

    var body: some View {
        VStack(alignment:.leading,spacing:12) {
            HStack {
                Text("检查字幕宽度").font(.title2.weight(.semibold))
                Text(verbatim: "\(audit.input.width) × \(audit.input.height) · 安全宽度 \(Int(audit.input.safeWidth.rounded())) px")
                    .foregroundStyle(.secondary).monospacedDigit()
                Spacer()
                Button("完成") { dismiss() }.keyboardShortcut(.cancelAction)
            }
            Text("仅限本次导出，缩小只影响烧录，拆句同步到字幕。")
                .font(.callout).foregroundStyle(.secondary)
            Divider()
            HStack(alignment:.top,spacing:16) {
                sidebar.frame(width:230)
                Divider()
                detail(current)
            }
            Divider()
            HStack {
                Button("上一句") { select(selected-1) }.disabled(selected == 0)
                Text("\(selected+1) / \(audit.entries.count)").monospacedDigit()
                Button("下一句") { select(selected+1) }.disabled(selected+1 >= audit.entries.count)
                Spacer()
                Text("已选 \(review.choices.count) 处").foregroundStyle(.secondary)
                Button("撤回本句") {
                    review.accept(.original,for:current)
                    proposed = .original
                    part = 0
                }.disabled(review.choices[current.id] == nil)
                Button("应用此方案") { review.accept(proposed,for:current) }
                    .buttonStyle(.borderedProminent)
                    .accessibilityLabel("应用到本次导出")
                    .disabled(proposed == .original || !current.mayApply(proposed) || review.choices[current.id] == proposed)
            }
        }
        .padding(20)
        .frame(width: min(950, max(740,(NSScreen.main?.visibleFrame.width ?? 1100)-100)),
               height: min(675, max(490,(NSScreen.main?.visibleFrame.height ?? 810)-130)))
        .background(BilineTheme.panelBg)
        .onAppear { select(audit.entries.firstIndex(where: \.overflow) ?? 0) }
        .onChange(of:proposed) { _,_ in part = 0 }
    }

    private func select(_ index: Int) {
        guard audit.entries.indices.contains(index) else { return }
        selected = index
        part = 0
        proposed = review.choices[audit.entries[index].id] ?? .original
    }

    private var sidebar: some View {
        ScrollViewReader { scroll in
            ScrollView {
                LazyVStack(alignment:.leading,spacing:5) {
                    ForEach(audit.entries.indices,id:\.self) { index in
                        let e = audit.entries[index]
                        Button { select(index) } label: {
                            VStack(alignment:.leading,spacing:4) {
                                HStack {
                                    Text("#\(e.cue.index)").monospacedDigit()
                                    Text(PacificTime.formatTimecode(ms:e.cue.startMs))
                                    Spacer()
                                    Text(review.choices[e.id]?.rawValue ?? (e.overflow ? "仍越界" : "已缩小"))
                                        .foregroundStyle(review.choices[e.id] != nil ? BilineTheme.teal : BilineTheme.warmGold)
                                }
                                .font(.caption)
                                let lines = audit.input.displayedLines(e.cue)
                                Text(lines.hasTop ? lines.topText : lines.bottomText)
                                    .lineLimit(2).multilineTextAlignment(.leading)
                            }
                            .padding(9).frame(maxWidth:.infinity,alignment:.leading)
                            .background(selected == index ? BilineTheme.warmGold.opacity(0.16) : BilineTheme.cardBg,
                                        in:RoundedRectangle(cornerRadius:8))
                            .contentShape(Rectangle())
                        }.buttonStyle(.plain).id(index)
                    }
                }
            }
            .onChange(of:selected) { _,value in scroll.scrollTo(value,anchor:.center) }
        }
    }

    private func detail(_ entry: WidthEntry) -> some View {
        let split = proposed == .split && entry.split.count == 2
        let displayed = split ? entry.split[min(1,part)] : entry.cue
        let metrics = split ? entry.splitTracks[min(1,part)] : (proposed == .fit ? entry.fitted : entry.tracks)
        return ScrollView {
            VStack(alignment:.leading,spacing:10) {
                Picker("对照方案",selection:$proposed) {
                    Text("当前排版").tag(WidthChoice.original)
                    if !entry.fitted.isEmpty && entry.fitted != entry.tracks { Text("单句缩小").tag(WidthChoice.fit) }
                    if !entry.split.isEmpty { Text("拆成两句").tag(WidthChoice.split) }
                }.pickerStyle(.segmented).labelsHidden()
                if split {
                    Picker("预览片段",selection:$part) {
                        Text("前半句").tag(0)
                        Text("后半句").tag(1)
                    }.pickerStyle(.segmented)
                }
                let fit = proposed == .fit
                ZStack {
                    RoundedRectangle(cornerRadius:9).fill(BilineTheme.canvasBg)
                    if let preview {
                        let image = magnified ? preview.subtitleRegion(for:audit.input) : preview.image
                        Image(decorative:image,scale:1)
                            .resizable().aspectRatio(contentMode:.fit)
                            .overlay {
                                GeometryReader { geo in
                                    let guides = preview.guideFractions(for: audit.input, magnified: magnified)
                                    Path { line in
                                        for fraction in guides {
                                            let x = fraction * geo.size.width
                                            line.move(to:CGPoint(x:x,y:0))
                                            line.addLine(to:CGPoint(x:x,y:geo.size.height))
                                        }
                                    }.stroke(Color.white.opacity(0.7),style:StrokeStyle(lineWidth:1,dash:[4,5]))
                                }
                            }
                    } else if unavailable {
                        Text("暂时无法预览")
                    } else { ProgressView() }
                }
                .frame(height: min(302,max(180,(NSScreen.main?.visibleFrame.height ?? 800)*0.33)))
                .help("虚线标出安全区，颜色以成片为准")
                .task(id: PreviewID(cue:displayed.id,fit:fit)) {
                    preview = nil
                    unavailable = false
                    do {
                        let result = try await WidthPreview.render(cue:displayed,input:audit.input,fit:fit)
                        if !Task.isCancelled { preview = result }
                    } catch {
                        if !Task.isCancelled { unavailable = true }
                    }
                }
                HStack {
                    Text("\(PacificTime.formatTimecode(ms:displayed.startMs)) – \(PacificTime.formatTimecode(ms:displayed.endMs))")
                        .monospacedDigit()
                    Spacer()
                    if let preview { Text(preview.usedSource ? "原片画面" : "纯色示意") }
                    Button(magnified ? "看全画面" : "放大字幕区") { magnified.toggle() }
                        .controlSize(.small)
                }.font(.caption).foregroundStyle(.secondary)
                ForEach(metrics.indices,id:\.self) { i in
                    let m = metrics[i]
                    HStack {
                        Text(audit.input.projectTrackName(for: m)).fontWeight(.medium)
                        Text(String(format:"%.0f → %.0f px  ·  字号 %.0f%%",m.original,m.rendered,m.sizeRatio * 100))
                            .monospacedDigit()
                        Spacer()
                        Text(overflowDescription(m))
                            .foregroundStyle(m.overflows ? BilineTheme.red : BilineTheme.teal)
                    }.font(.system(size:12))
                }
                Divider()
                let lines = audit.input.displayedLines(displayed)
                if lines.hasTop { Text(lines.topText).textSelection(.enabled) }
                if lines.hasBottom { Text(lines.bottomText).textSelection(.enabled).foregroundStyle(.secondary) }
                if entry.cue.isLocked {
                    Text("此句已锁定，仅可预览。").foregroundStyle(.secondary)
                } else if audit.input.placement.fittingWidth == 0 {
                    Text("偏移已越界，请在「版面安全」调整 X 或归零。")
                        .foregroundStyle(BilineTheme.warmGold)
                } else if !entry.mayApply(proposed) {
                    Text("请检查对齐和偏移，或精简文字、缩小字号。")
                        .foregroundStyle(BilineTheme.warmGold)
                } else if !split && entry.split.isEmpty {
                    Text("时长或文字不足，无法拆句，原时间不变。").font(.caption).foregroundStyle(.secondary)
                }
            }
            .padding(.trailing,5)
        }
    }

    private func overflowDescription(_ m: TrackWidth) -> String {
        var labels = [String]()
        if m.leftOverflow > 0 { labels.append("左超 \(Int(ceil(m.leftOverflow))) px") }
        if m.rightOverflow > 0 { labels.append("右超 \(Int(ceil(m.rightOverflow))) px") }
        return labels.isEmpty ? "安全区内" : labels.joined(separator: " · ")
    }

    private struct PreviewID: Equatable { let cue:UUID; let fit:Bool }
}
