import Foundation

extension MediaStamp {
    /// APFS moves retain the file ID. A cross-volume move may assign a fresh one.
    func identifiesMovedFile(at url: URL) -> Bool {
        guard let moved = try? MediaStamp(url), let contentDigest,
              size == moved.size, contentDigest == moved.contentDigest else { return false }
        return device != moved.device || inode == moved.inode
    }

    static func samePath(_ lhs: URL, _ rhs: URL) -> Bool {
        lhs.resolvingSymlinksInPath().standardizedFileURL.path ==
            rhs.resolvingSymlinksInPath().standardizedFileURL.path
    }

    static func verifiedDeliveries(_ files: [(url: URL, stamp: MediaStamp)]) throws {
        guard !files.isEmpty else { throw ExportDestination.ExportError.destinationChanged }
        for file in files {
            guard let live = try? MediaStamp(file.url), live == file.stamp else {
                throw ExportDestination.ExportError.destinationChanged
            }
        }
    }
}

extension SQLiteStore {
    /// A delivery changes the export status and, after a verified move, the media link.
    /// The latest project is read inside BEGIN IMMEDIATE. Never save the rendering cues.
    @discardableResult
    public func commitPublishedExport(
        projectId: UUID, expectedCueRevision: Double,
        expectedSourceURL: URL?, expectedSourceStamp: MediaStamp?,
        deliveries: [(url: URL, stamp: MediaStamp)],
        movedOriginalURL: URL? = nil, deliveredVideoURL: URL? = nil,
        summary: String
    ) throws -> BilineProject {
        try commitExportAndReceipt(
            projectId: projectId, expectedCueRevision: expectedCueRevision,
            expectedSourceURL: expectedSourceURL, expectedSourceStamp: expectedSourceStamp,
            deliveries: deliveries, movedOriginalURL: movedOriginalURL, deliveredVideoURL: deliveredVideoURL,
            summary: summary, recordCompletion: {}
        )
    }

    func commitExportAndReceipt(
        projectId: UUID, expectedCueRevision: Double,
        expectedSourceURL: URL?, expectedSourceStamp: MediaStamp?,
        deliveries: [(url: URL, stamp: MediaStamp)],
        movedOriginalURL: URL?, deliveredVideoURL: URL?,
        summary: String, verifyReceipt: () throws -> Void = {}, recordCompletion: () throws -> Void
    ) throws -> BilineProject {
        var saved: BilineProject?
        try transaction {
            try Task.checkCancellation()
            try verifyReceipt()
            let live = try projectSnapshot(id: projectId)
            let revisionMatches = live.revision == expectedCueRevision
            var project = live.project
            try MediaStamp.verifiedDeliveries(deliveries)
            guard (movedOriginalURL == nil) == (deliveredVideoURL == nil) else {
                throw MediaPreflightError.sourceChanged
            }

            if let deliveredVideoURL, let movedOriginalURL {
                guard let source = expectedSourceURL, let expectedSourceStamp,
                      expectedSourceStamp.identifiesMovedFile(at: movedOriginalURL),
                      let boundPath = project.videoPath,
                      let movie = deliveries.first, MediaStamp.samePath(movie.url, deliveredVideoURL) else {
                    throw MediaPreflightError.sourceChanged
                }
                let binding = URL(fileURLWithPath: boundPath)
                let pointsToDelivered = MediaStamp.samePath(binding, deliveredVideoURL)
                guard pointsToDelivered || MediaStamp.samePath(binding, source) else {
                    throw ProjectWriteError.conflict
                }
                if !pointsToDelivered {
                    // If another window imported a new file at the old path, it owns that binding.
                    // A permissions error or a broken symlink must not be interpreted as an empty slot.
                    guard Self.isVacantAfterMove(source) else { throw MediaPreflightError.sourceChanged }
                    project.videoPath = deliveredVideoURL.path
                    if !revisionMatches {
                        // A peer edited only the manuscript after the move. Rescue a dangling
                        // link without marking the newer manuscript as delivered.
                        try saveProject(project, existingOnly: true)
                        return
                    }
                }
            } else if let source = expectedSourceURL {
                guard let bound = project.videoPath,
                      MediaStamp.samePath(URL(fileURLWithPath: bound), source),
                      let expectedSourceStamp, (try? MediaStamp(source)) == expectedSourceStamp else {
                    throw MediaPreflightError.sourceChanged
                }
            }
            guard revisionMatches else { throw ProjectWriteError.conflict }
            try Task.checkCancellation()
            project.plan[.exportBurn] = .completed(summary: summary)
            if project != live.project { try saveProject(project, existingOnly: true) }
            try recordCompletion()
            saved = project
        }
        guard let saved else { throw ProjectWriteError.conflict }
        return saved
    }

    static func isVacantAfterMove(_ url: URL) -> Bool {
        do {
            _ = try FileManager.default.attributesOfItem(atPath: url.path)
        } catch let error as CocoaError {
            return error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile
        } catch {
            return false
        }
        return false
    }
}
