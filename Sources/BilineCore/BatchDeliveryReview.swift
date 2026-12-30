import Foundation

/// A confirmation belongs to one receipt, one open store and the exact project and
/// media observed when the user opened the sheet. It never grants permission to move.
public struct BatchDeliveryReview: Identifiable, Equatable, Sendable {
    public enum Action: Equatable, Sendable {
        case resume, repairLink, archive, unavailable
    }

    public var id: UUID { record.id }
    public let record: BatchDeliveryRecord
    public let action: Action
    public let detail: String
    public let projectTitle: String
    fileprivate let session: String
    fileprivate let generation: Int64
    fileprivate let revision: Double
    fileprivate let projectDate: Date
    fileprivate let currentMedia: String?
    fileprivate let currentStamp: MediaStamp?
    fileprivate let backupStamp: MediaStamp?

    var matchesOriginalBinding: Bool {
        guard action == .resume, record.expectedRevision == revision, let currentMedia,
              let source = record.sourceURL, MediaStamp.samePath(source, URL(fileURLWithPath: currentMedia)),
              let movie = record.files.first else { return false }
        return SQLiteStore.isVacantAfterMove(source) ||
            (MediaStamp.samePath(movie.url, source) && movie.stamp == currentStamp)
    }

    public enum ReviewError: LocalizedError {
        case changed, closed, notEligible
        public var errorDescription: String? {
            switch self {
            case .changed: return "工程、文件或交付记录已有变化，请刷新后重新确认。"
            case .closed: return "这条交付记录已结束核对。"
            case .notEligible: return "这条交付记录不适用此操作，请先核对当前状态。"
            }
        }
    }
}

extension SQLiteStore {
    /// This read never completes a move, changes a binding or writes a receipt.
    public func reviewBatchDelivery(id: UUID) throws -> BatchDeliveryReview {
        try reviewDelivery(try receipt(id))
    }

    public func pendingDeliveryReviews(projectId: UUID? = nil) throws -> [BatchDeliveryReview] {
        try batchReceipts(projectId: projectId).map(reviewDelivery)
    }

    private func reviewDelivery(_ raw: BatchDeliveryRecord) throws -> BatchDeliveryReview {
        guard !raw.isClosed else { throw BatchDeliveryReview.ReviewError.closed }
        let current = try projectSnapshot(id: raw.projectId)
        let binding = current.project.videoPath.map { URL(fileURLWithPath: $0) }
        let currentStamp = binding.flatMap { try? MediaStamp($0) }
        let backupStamp = raw.originalInBin.flatMap { try? MediaStamp($0) }
        var row = raw
        func review(_ action: BatchDeliveryReview.Action, _ detail: String) -> BatchDeliveryReview {
            BatchDeliveryReview(
                record: row, action: action, detail: detail, projectTitle: current.project.title,
                session: deliverySession, generation: raw.generation, revision: current.revision,
                projectDate: current.project.updatedAt, currentMedia: current.project.videoPath,
                currentStamp: currentStamp, backupStamp: backupStamp
            )
        }
        do {
            if row.stage == .preparingMove { try row.resolveMove() }
            try MediaStamp.verifiedDeliveries(row.deliveries)
        } catch {
            return review(.unavailable, "成品、附件或回收站原片缺失或有变动，请恢复原文件后刷新。")
        }

        let revised = current.revision != row.expectedRevision
        if let source = row.sourceURL {
            guard let original = row.sourceStamp, let binding else {
                return review(.unavailable, "请先检查工程的视频关联。")
            }
            let linkedToSource = MediaStamp.samePath(binding, source)
            if row.movedOriginal {
                guard let backup = row.originalInBin, original.identifiesMovedFile(at: backup),
                      let movie = row.deliveredVideoURL else {
                    return review(.unavailable, "回收站中的原片无法核实，请检查原片备份。")
                }
                if !MediaStamp.samePath(binding, movie) {
                    if linkedToSource && Self.isVacantAfterMove(source) {
                        if revised {
                            return review(.repairLink, "原片已移走，新稿仍指向空路径。可先把视频关联修复到已核实的成片。")
                        }
                    } else {
                        guard currentStamp != nil else { return review(.unavailable, "工程当前关联的视频不可用。") }
                        return review(.archive, "工程已关联其他视频，旧交付不能写回。")
                    }
                }
            } else {
                guard (try? MediaStamp(source)) == original else {
                    return review(.unavailable, "原片已变化或无法读取，请恢复原文件后刷新。")
                }
                if !linkedToSource {
                    guard currentStamp != nil else { return review(.unavailable, "工程当前关联的视频不可用。") }
                    return review(.archive, "工程已关联其他视频，旧交付不能写回。")
                }
            }
        }
        if revised { return review(.archive, "工程已有新稿，旧交付不能标记新稿为已完成。") }
        return review(.resume, row.movedOriginal ? "原片已移走，仅同步交付记录。" : "已交付文件核对通过。")
    }

    /// The transaction repeats the read after the modal returns. A different file,
    /// newer manuscript or another window's resolution invalidates the confirmation.
    private func resolveDeliveryReview(_ approved: BatchDeliveryReview, action: BatchDeliveryReview.Action) throws {
        guard approved.action == action else { throw BatchDeliveryReview.ReviewError.notEligible }
        try transaction {
            let raw = try receipt(approved.id)
            let current = try reviewDelivery(raw)
            guard current == approved else { throw BatchDeliveryReview.ReviewError.changed }
            var row = current.record
            if raw.stage == .preparingMove {
                try registerRecoveredSource(row)
                guard try reviewDelivery(raw) == approved else { throw BatchDeliveryReview.ReviewError.changed }
            }
            switch action {
            case .archive:
                row.stage = .superseded
                row.generation = raw.generation + 1
                try writeBatchReceipt(row)
            case .repairLink:
                var live = try projectSnapshot(id: row.projectId).project
                guard let source = row.sourceURL, let movie = row.deliveredVideoURL,
                      let path = live.videoPath, MediaStamp.samePath(URL(fileURLWithPath: path), source),
                      Self.isVacantAfterMove(source) else { throw BatchDeliveryReview.ReviewError.changed }
                if raw.stage == .preparingMove { try writeBatchReceipt(row) }
                live.videoPath = movie.path
                try saveProject(live, existingOnly: true)
            default:
                throw BatchDeliveryReview.ReviewError.notEligible
            }
        }
    }

    public func archiveSupersededDelivery(_ approved: BatchDeliveryReview) throws {
        try resolveDeliveryReview(approved, action: .archive)
    }

    public func repairDeliveredVideoLink(_ approved: BatchDeliveryReview) throws {
        try resolveDeliveryReview(approved, action: .repairLink)
    }
}
