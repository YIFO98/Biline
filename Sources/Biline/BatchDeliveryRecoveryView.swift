import BilineCore
import SwiftUI

/// Review is opt-in. Displaying a receipt never enqueues a job or grants a move.
struct BatchDeliveryRecoveryView: View {
    @EnvironmentObject private var state: AppState
    @ObservedObject var batch: BatchPipelineStore
    @State private var reviews: [BatchDeliveryReview] = []
    @State private var error: String?
    @State private var request: Request?

    private enum Request {
        case move(BatchDeliveryReview)
        case archive(BatchDeliveryReview)
        case repair(BatchDeliveryReview)

        var title: String {
            switch self {
            case .move: return "继续移动原片？"
            case .archive: return "结束核对这条旧回执？"
            case .repair: return "修复工程的视频关联？"
            }
        }

        var confirm: (title: String, accessibilityLabel: String) {
            switch self {
            case .move: return ("排队待确认", "加入队列，待确认")
            case .archive: return ("仅归档旧回执", "仅归档这条旧回执")
            case .repair: return ("修复视频关联", "仅修复视频关联")
            }
        }

        var message: String {
            switch self {
            case .move(let review):
                return "「\(review.record.title)」已有 \(review.record.outputPaths.count) 件成品，须在批量确认中允许移片并校验通过，原片才会移入字轨回收站。"
            case .archive(let review):
                let name = review.record.outputPaths.first.map { URL(fileURLWithPath: $0).lastPathComponent }
                return "仅归档「\(review.record.title)」的旧回执，保留工程和文件，新稿不会标为已完成。\n\n\(name ?? "成品") · 共 \(review.record.outputPaths.count) 件"
            case .repair(let review):
                return "「\(review.projectTitle)」原片路径失效，将关联至以下成片，保留新稿和交付状态，不移动文件。\n\(review.record.deliveredVideoURL?.path ?? "")"
            }
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            if !batch.isRunning && (!reviews.isEmpty || error != nil) {
                VStack(alignment: .leading, spacing: 9) {
                    HStack {
                        Label("已交付，待核对", systemImage: "doc.text.magnifyingglass")
                            .font(.headline)
                        Spacer()
                        Button("刷新", action: refresh)
                            .controlSize(.small)
                    }
                    if let error {
                        Text(error).foregroundStyle(BilineTheme.red)
                    } else {
                        Text("核对成品免费，不重复转写、翻译或烧录。")
                            .foregroundStyle(.secondary)
                        ForEach(reviews) { review in
                            Divider()
                            row(review)
                        }
                    }
                }
                .font(.callout)
                .padding(14)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(BilineTheme.panelBg, in: RoundedRectangle(cornerRadius: 10))
            }
        }
        .alert(request?.title ?? "核对交付", isPresented: Binding(
            get: { request != nil },
            set: { if !$0 { request = nil } }
        ), presenting: request) { action in
            Button(action.confirm.title) { confirm(action) }
                .accessibilityLabel(action.confirm.accessibilityLabel)
            Button("取消", role: .cancel) {}
        } message: { action in
            Text(action.message)
        }
        .onAppear(perform: refresh)
        .onChange(of: batch.isRunning) { _, running in
            if running { request = nil } else { refresh() }
        }
        .onChange(of: batch.items.map(\.id)) { _, _ in refresh() }
        .onChange(of: batch.deliveryReviewRevision) { _, _ in refresh() }
        .onReceive(NotificationCenter.default.publisher(for: .bilineProjectsChanged)) { _ in refresh() }
    }

    private var permitsMove: Bool {
        batch.recipe.willBurnVideo && batch.recipe.sourceVideoAction == .trashOriginalAndKeepName
    }

    private func row(_ review: BatchDeliveryReview) -> some View {
        let record = review.record
        let exists = batch.items.contains { $0.projectId == record.projectId }
        let name = record.outputPaths.first.map { URL(fileURLWithPath: $0).lastPathComponent } ?? record.title
        return VStack(alignment: .leading, spacing: 5) {
            HStack {
                Text(record.title).fontWeight(.medium).lineLimit(1).truncationMode(.middle)
                Spacer()
                Text(PacificTime.shortTimestamp(record.createdAt))
                    .foregroundStyle(.secondary)
            }
            Text("\(name) · \(record.outputPaths.count) 件")
                .lineLimit(1).truncationMode(.middle)
                .help(record.outputPaths.joined(separator: "\n"))
            if record.title != review.projectTitle {
                Text("当前工程「\(review.projectTitle)」")
                    .lineLimit(1).truncationMode(.middle)
            }
            Text(review.detail)
                .foregroundColor(review.action == .resume ? BilineTheme.textSecondary : BilineTheme.warmGold)
                .fixedSize(horizontal: false, vertical: true)
            switch review.action {
            case .archive:
                Button("结束核对…") { request = .archive(review) }
            case .repairLink:
                Button("修复视频关联…") { request = .repair(review) }
            case .unavailable:
                EmptyView()
            case .resume:
                if exists {
                    Text("请先从队列移除此工程，再核对成品。")
                        .foregroundStyle(.secondary)
                } else {
                    HStack {
                        Button(record.movedOriginal ? "核对移片记录" : "核对 · 留原片") {
                            enqueue(review, requestMove: false)
                        }
                        .accessibilityLabel(record.movedOriginal ? "原片已移，核对记录" : "核对并保留原片")
                        if record.canRequestSourceMove && permitsMove {
                            Button("请求继续移片…") { request = .move(review) }
                        }
                    }
                }
            }
        }
        .buttonStyle(.bordered)
    }

    private func refresh() {
        guard !batch.isRunning else { return }
        do {
            reviews = try batch.deliveryReviews(store: state.store)
            error = nil
        } catch {
            self.error = "无法读取待核对记录。\(error.localizedDescription)"
        }
    }

    private func confirm(_ action: Request) {
        do {
            switch action {
            case .move(let review):
                enqueue(review, requestMove: true)
                return
            case .archive(let review):
                try batch.archiveSupersededDelivery(review, store: state.store)
                state.showToast("旧回执已归档，工程和文件均保留。")
            case .repair(let review):
                try batch.repairDeliveredVideoLink(review, store: state.store)
                state.showToast("已修复视频关联，新稿未改动。")
            }
        } catch {
            state.showToast(error.localizedDescription)
        }
        refresh()
    }

    private func enqueue(_ review: BatchDeliveryReview, requestMove: Bool) {
        do {
            if requestMove && !permitsMove {
                state.showToast("原片设置已变动，请重新核对。")
                return
            }
            try batch.enqueueRecovery(
                review.record, store: state.store, allowSourceMove: requestMove, confirmedReview: review
            )
            state.showToast("已加入核对队列，请查看明细再确认。")
        } catch {
            state.showToast(error.localizedDescription)
        }
        refresh()
    }
}
