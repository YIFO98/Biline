import Foundation

/// Local evidence for one publication. Neither a quote nor permission to move a file.
/// A fresh queue row may only recover the named delivery, never start a pipeline on its behalf.
public struct BatchDeliveryRecord: Codable, Sendable, Identifiable, Equatable {
    public enum Origin: String, Codable, Sendable { case batch, workbench }

    struct File: Codable, Sendable, Equatable {
        let url: URL
        let stamp: MediaStamp
    }

    enum Stage: String, Codable, Sendable {
        case published, preparingMove, moved, completed, superseded
    }

    public let id: UUID
    public let origin: Origin
    public let projectId: UUID
    public let title: String
    public let createdAt: Date
    public let itemCostUSD: Double
    public let sourceURL: URL?
    public let sourceStamp: MediaStamp?
    public private(set) var originalInBin: URL?
    let expectedRevision: Double
    let requestedCleanup: Bool
    var generation: Int64 = 0
    var stage: Stage = .published
    var files: [File]

    public var isCompleted: Bool { stage == .completed }
    public var isSuperseded: Bool { stage == .superseded }
    public var isClosed: Bool { isCompleted || isSuperseded }
    public var movedOriginal: Bool { stage == .moved || (isClosed && originalInBin != nil) }
    var moveOutstanding: Bool { requestedCleanup && !movedOriginal && !isClosed }
    public var canRequestSourceMove: Bool { origin == .batch && moveOutstanding }
    public var outputPaths: [String] { files.map(\.url.path) }
    public var deliveredVideoURL: URL? { sourceStamp == nil ? nil : files.first?.url }
    var deliveries: [(url: URL, stamp: MediaStamp)] { files.map { ($0.url, $0.stamp) } }

    public init(
        id: UUID = UUID(), origin: Origin = .batch, projectId: UUID, title: String, expectedRevision: Double,
        sourceURL: URL?, sourceStamp: MediaStamp?, requestsCleanup: Bool, costUSD: Double,
        deliveries: [(url: URL, stamp: MediaStamp)]
    ) {
        self.id = id
        self.origin = origin
        self.projectId = projectId
        self.title = title
        self.createdAt = Date()
        self.expectedRevision = expectedRevision
        self.sourceURL = sourceURL
        self.sourceStamp = sourceStamp
        self.requestedCleanup = requestsCleanup && sourceURL != nil && sourceStamp != nil
        self.itemCostUSD = costUSD
        self.files = deliveries.map { File(url: $0.url, stamp: $0.stamp) }
    }

    mutating func reserveBackup(_ url: URL) {
        originalInBin = url
        stage = .preparingMove
        generation += 1
    }

    /// A process can end between the filesystem move and the SQLite commit. Recover
    /// only from the pre-recorded backup and the exact file identities, never by name alone.
    mutating func resolveMove() throws {
        guard stage == .preparingMove, let backup = originalInBin, let source = sourceURL,
              let sourceStamp, let movie = files.first else { throw CocoaError(.fileReadCorruptFile) }
        if SQLiteStore.isVacantAfterMove(backup), (try? MediaStamp(source)) == sourceStamp {
            originalInBin = nil
            stage = .published
        } else {
            guard sourceStamp.identifiesMovedFile(at: backup) else { throw MediaPreflightError.sourceChanged }
            let preferred = SubtitleBurner.preferredURLAfterMove(original: source, burned: movie.url)
            let candidates = [movie.url, preferred].compactMap { $0 }
                .filter { movie.stamp.identifiesMovedFile(at: $0) }
            guard candidates.count == 1, let final = candidates.first else {
                throw ExportDestination.ExportError.destinationChanged
            }
            files[0] = File(url: final, stamp: try MediaStamp(final))
            stage = .moved
        }
        generation += 1
    }
}

extension SQLiteStore {
    /// Can also be invoked inside the same write transaction as publishVerifiedGroup.
    public func registerBatchDelivery(_ receipt: BatchDeliveryRecord) throws {
        guard receipt.generation == 0, receipt.stage == .published, !receipt.files.isEmpty else {
            throw ProjectWriteError.conflict
        }
        try writeBatchReceipt(receipt)
    }

    func receipt(_ id: UUID) throws -> BatchDeliveryRecord {
        guard let row = try batchReceipts(taskId: id).first else { throw ProjectWriteError.deleted }
        return row
    }

    public func batchDelivery(id: UUID) throws -> BatchDeliveryRecord {
        let row = try receipt(id)
        guard row.stage == .preparingMove else { return row }
        var recovered = row
        try transaction {
            recovered = try receipt(id)
            if recovered.stage == .preparingMove {
                try recovered.resolveMove()
                try registerRecoveredSource(recovered)
                try writeBatchReceipt(recovered)
            }
        }
        return recovered
    }

    /// Reading the list does not execute cleanup or change a media association.
    public func pendingBatchDeliveries(projectId: UUID? = nil) throws -> [BatchDeliveryRecord] {
        try batchReceipts(projectId: projectId).map { row in
            guard row.stage == .preparingMove else { return row }
            // If evidence is incomplete the row must stay visible, but a retry must stop.
            var preview = row
            do { try preview.resolveMove() } catch { return row }
            return preview
        }
    }

    /// Automatic association is limited to one dangling media reference. An intact
    /// original always denotes a fresh enqueue, even if prior deliveries exist.
    public func orphanedBatchDelivery(for project: BilineProject) throws -> BatchDeliveryRecord? {
        // A caller's project may be an old history-window snapshot. Only use its ID.
        let reviews = try pendingDeliveryReviews(projectId: project.id)
        let candidates = reviews.compactMap { review -> BatchDeliveryRecord? in
            let row = review.record
            guard row.origin == .batch, row.movedOriginal, review.matchesOriginalBinding else { return nil }
            return row
        }
        guard candidates.count <= 1 else { throw ProjectWriteError.conflict }
        return candidates.first
    }

    func registerRecoveredSource(_ row: BatchDeliveryRecord) throws {
        guard row.movedOriginal, let backup = row.originalInBin,
              let original = row.sourceURL, let stamp = row.sourceStamp else { return }
        try recordSourceVideoTrashLocked(
            title: row.title, originalPath: original.path, trashedPath: backup.path,
            byteSize: Int64(clamping: stamp.size)
        )
    }

    /// Reserve a unique, known backup before the irreversible boundary. Then recheck
    /// everything under the write lock and retain the actual final paths before notifying UI.
    public func moveBatchOriginal(id: UUID, bin: URL) throws -> BatchDeliveryRecord {
        var row = try batchDelivery(id: id)
        guard row.moveOutstanding, let source = row.sourceURL, let sourceStamp = row.sourceStamp,
              let movie = row.files.first, bin.isFileURL else { throw ProjectWriteError.conflict }
        let fm = FileManager.default
        try fm.createDirectory(at: bin, withIntermediateDirectories: true)
        let filename = source.lastPathComponent.utf8.count < 180 ? source.lastPathComponent : "original"
        let backup = bin.appendingPathComponent("\(id.uuidString)_\(filename)")
        guard Self.isVacantAfterMove(backup) else { throw ExportDestination.ExportError.destinationChanged }
        try Task.checkCancellation()
        row.reserveBackup(backup)
        try writeBatchReceipt(row)
        try transaction {
            try Task.checkCancellation()
            guard try receipt(id).generation == row.generation else { throw ProjectWriteError.conflict }
            let live = try TaskLifecycleGuards.verifyPreTrashSourceAndDeliveries(
                projectId: row.projectId, expectedRevision: row.expectedRevision,
                expectedSourceURL: source, expectedSourceStamp: sourceStamp,
                expectedDeliveries: row.deliveries, store: self
            )
            guard live.revision == row.expectedRevision else { throw ProjectWriteError.conflict }
            try Task.checkCancellation()
            let result = try SubtitleBurner.replaceOriginalMovingToBilineTrash(
                originalURL: source, burnedURL: movie.url, bilineTrashDir: bin,
                expectedOriginalStamp: sourceStamp, expectedBurnedStamp: movie.stamp,
                reservedTrashURL: backup
            )
            try row.resolveMove()
            guard row.movedOriginal, let actual = row.deliveredVideoURL,
                  MediaStamp.samePath(actual, result.outputURL) else { throw MediaPreflightError.sourceChanged }
            try registerRecoveredSource(row)
            try writeBatchReceipt(row)
        }
        return row
    }

    /// The project update and delivery completion share one transaction. Repeating a
    /// completed task cannot move files, publish new ones or create a cue revision.
    public func finishBatchDelivery(id: UUID, summary: String? = nil) throws -> BatchDeliveryRecord {
        var row = try batchDelivery(id: id)
        guard !row.isSuperseded else { throw BatchDeliveryReview.ReviewError.closed }
        if row.isCompleted {
            try MediaStamp.verifiedDeliveries(row.deliveries)
            return row
        }
        let expected = row
        _ = try commitExportAndReceipt(
            projectId: row.projectId, expectedCueRevision: row.expectedRevision,
            expectedSourceURL: row.sourceURL, expectedSourceStamp: row.sourceStamp,
            deliveries: row.deliveries, movedOriginalURL: row.originalInBin,
            deliveredVideoURL: row.movedOriginal ? row.deliveredVideoURL : nil,
            summary: summary ?? (row.origin == .batch ? "批量交付完成" : "工作台交付完成"),
            verifyReceipt: {
                guard try self.receipt(id) == expected else { throw BatchDeliveryReview.ReviewError.changed }
            }
        ) {
            row.stage = .completed
            row.generation += 1
            try self.writeBatchReceipt(row)
        }
        return row
    }
}
