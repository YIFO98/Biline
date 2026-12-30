import CryptoKit
import Foundation

/// Validates path aliases, hard links, metadata, and sampled/full content digests before writing.
public struct ExportDestination: Sendable {
    public let url: URL
    private let sources: [URL]
    private let existing: Identity?

    public var hasExistingFile: Bool { existing != nil }

    public struct StagedItem: Sendable {
        public let destination: ExportDestination
        public let stagedURL: URL
        public let allowOverwrite: Bool
        public let expectedStagedStamp: MediaStamp?
        let expectedSubtitleText: String?

        public init(
            destination: ExportDestination,
            stagedURL: URL,
            allowOverwrite: Bool,
            expectedStagedStamp: MediaStamp? = nil,
            expectedSubtitleText: String? = nil
        ) {
            self.destination = destination
            self.stagedURL = stagedURL
            self.allowOverwrite = allowOverwrite
            self.expectedStagedStamp = expectedStagedStamp
            self.expectedSubtitleText = expectedSubtitleText
        }
    }

    private struct Identity: Equatable, Sendable {
        let volume: UInt64
        let inode: UInt64
        let modified: Date?
        let size: UInt64
        let contentDigest: Data

        init?(_ url: URL) throws {
            let attrs: [FileAttributeKey: Any]
            do {
                attrs = try FileManager.default.attributesOfItem(atPath: url.path)
            } catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
                return nil
            }
            guard attrs[.type] as? FileAttributeType == .typeRegular,
                  let device = attrs[.systemNumber] as? NSNumber,
                  let number = attrs[.systemFileNumber] as? NSNumber else {
                throw ExportError.notRegularFile
            }
            volume = device.uint64Value
            inode = number.uint64Value
            modified = attrs[.modificationDate] as? Date
            size = (attrs[.size] as? NSNumber)?.uint64Value ?? 0
            contentDigest = try Self.computeContentFingerprint(url: url, size: size)
        }

        /// Fast content fingerprint: full SHA-256 for files <= 2 MB, or head/mid/tail 64 KB + size
        /// SHA-256 for large media files. Catches in-place same-size preserved-mtime edits (`P0-D`).
        static func computeContentFingerprint(url: URL, size: UInt64) throws -> Data {
            let handle = try FileHandle(forReadingFrom: url)
            defer { try? handle.close() }
            var hasher = SHA256()
            var leSize = size.littleEndian
            withUnsafeBytes(of: &leSize) { hasher.update(bufferPointer: $0) }
            if size <= 2_097_152 {
                while true {
                    let chunk = try handle.read(upToCount: 65_536) ?? Data()
                    if chunk.isEmpty { break }
                    hasher.update(data: chunk)
                }
            } else {
                let window: UInt64 = 65_536
                let offsets: [UInt64] = [0, size / 2 - window / 2, size - window]
                for offset in offsets {
                    try handle.seek(toOffset: offset)
                    if let chunk = try handle.read(upToCount: Int(window)), !chunk.isEmpty {
                        hasher.update(data: chunk)
                    }
                }
            }
            return Data(hasher.finalize())
        }

        func isSameFile(as other: Identity) -> Bool {
            volume == other.volume && inode == other.inode
        }
    }

    public enum ExportError: LocalizedError {
        case sourceCollision, notRegularFile, destinationChanged, existingFileCollision(String), stagedArtifactChanged(String)
        public var errorDescription: String? {
            switch self {
            case .sourceCollision: return "导出文件与原片或原字幕相同，请更换文件名或目录。"
            case .notRegularFile: return "不能覆盖文件夹、符号链接或特殊文件，请更换导出位置。"
            case .destinationChanged: return "导出期间目标文件已被更改，已保留现有文件。请换名重试。"
            case .existingFileCollision(let name):
                return "目标目录已存在同名交付文件「\(name)」，已停止覆盖以保护既有成品。请改用新名称或通过「另存为…」确认替换。"
            case .stagedArtifactChanged(let name):
                return "暂存成品「\(name)」在发布前已发生变化或损坏，已中止整组发布并保留原有文件。"
            }
        }
    }

    public init(url: URL, protecting sources: [URL]) throws {
        guard url.isFileURL else { throw ExportError.notRegularFile }
        self.url = url
        self.sources = sources
        self.existing = try Identity(url)
        let output = url.standardizedFileURL.resolvingSymlinksInPath()
        for source in sources {
            let input = source.standardizedFileURL.resolvingSymlinksInPath()
            if input.path == output.path { throw ExportError.sourceCollision }
            if let existing, let original = try Identity(input), existing.isSameFile(as: original) {
                throw ExportError.sourceCollision
            }
        }
    }

    public static func canTrashWorkDirectory(
        _ dir: URL, root: URL, projectID: UUID, sourcePaths: [String]
    ) throws -> Bool {
        let keys: Set<URLResourceKey> = [.isDirectoryKey, .isSymbolicLinkKey]
        guard dir.lastPathComponent == projectID.uuidString,
              (root.lastPathComponent == "Work" || root.lastPathComponent == "Biline_Work"),
              dir.standardizedFileURL.deletingLastPathComponent().path == root.standardizedFileURL.path else { return false }
        for folder in [dir, root, root.deletingLastPathComponent()] {
            let values = try folder.resourceValues(forKeys: keys)
            guard values.isDirectory == true, values.isSymbolicLink != true else { return false }
        }
        let base = dir.resolvingSymlinksInPath().standardizedFileURL.path
        for path in sourcePaths {
            let url = URL(fileURLWithPath: path)
            for candidate in [url.standardizedFileURL, url.resolvingSymlinksInPath().standardizedFileURL] {
                if candidate.path == base || candidate.path.hasPrefix(base + "/") { return false }
            }
        }
        return true
    }

    public func validateReadyForPublish(allowOverwrite: Bool) throws {
        let current = try ExportDestination(url: url, protecting: sources)
        guard current.existing == existing else { throw ExportError.destinationChanged }
        if !allowOverwrite && existing != nil {
            throw ExportError.existingFileCollision(url.lastPathComponent)
        }
    }

    func publish(_ staging: URL, allowOverwrite: Bool = true) throws {
        try validateReadyForPublish(allowOverwrite: allowOverwrite)
        if existing != nil {
            _ = try FileManager.default.replaceItemAt(url, withItemAt: staging)
        } else {
            try FileManager.default.moveItem(at: staging, to: url)
        }
    }

    public static func publishStagedGroup(_ items: [StagedItem], rollbackBackupDir: URL) throws -> [URL] {
        try publishChecked(items, rollbackBackupDir: rollbackBackupDir, verify: {}).map(\.url)
    }

    /// Keep the final check and the filesystem commit synchronous. Roll back only files
    /// still identifiable as this operation's writes, never a later occupant of a path.
    static func publishChecked(
        _ items: [StagedItem], rollbackBackupDir: URL,
        store: SQLiteStore? = nil,
        verify: () throws -> Void,
        record: ([(url: URL, stamp: MediaStamp)]) throws -> Void = { _ in }
    ) throws -> [(url: URL, stamp: MediaStamp)] {
        guard !items.isEmpty else { return [] }
        let fm = FileManager.default
        var targets = Set<String>()
        let staged = try items.map { item -> MediaStamp in
            let target = item.destination.url
            guard targets.insert(target.standardizedFileURL.path).inserted else {
                throw ExportError.existingFileCollision(target.lastPathComponent)
            }
            let attrs = try fm.attributesOfItem(atPath: item.stagedURL.path)
            guard attrs[.type] as? FileAttributeType == .typeRegular else { throw ExportError.notRegularFile }
            let stamp = try MediaStamp(item.stagedURL)
            if let expected = item.expectedStagedStamp, stamp != expected {
                throw ExportError.stagedArtifactChanged(target.lastPathComponent)
            }
            if let text = item.expectedSubtitleText, try Data(contentsOf: item.stagedURL) != Data(text.utf8) {
                throw ExportError.stagedArtifactChanged(target.lastPathComponent)
            }
            try item.destination.validateReadyForPublish(allowOverwrite: item.allowOverwrite)
            return stamp
        }
        try fm.createDirectory(at: rollbackBackupDir, withIntermediateDirectories: true)
        var installed: [(target: URL, original: URL?, produced: MediaStamp)] = []
        var result: [(url: URL, stamp: MediaStamp)] = []
        func install() throws {
            try verify()
            for (index, item) in items.enumerated() {
                let target = item.destination.url
                let stage = item.stagedURL
                try fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
                let backup: URL?
                if item.destination.hasExistingFile {
                    let copy = rollbackBackupDir.appendingPathComponent(UUID().uuidString)
                    try fm.copyItem(at: target, to: copy)
                    backup = copy
                } else {
                    backup = nil
                }
                // A backup copy can take time. Validate after it, immediately before the rename.
                try Task.checkCancellation()
                guard (try? MediaStamp(stage)) == staged[index] else {
                    throw ExportError.stagedArtifactChanged(target.lastPathComponent)
                }
                try item.destination.validateReadyForPublish(allowOverwrite: item.allowOverwrite)
                if backup != nil {
                    _ = try fm.replaceItemAt(target, withItemAt: stage, options: .usingNewMetadataOnly)
                } else {
                    try fm.moveItem(at: stage, to: target)
                }
                installed.append((target, backup, staged[index]))
            }
            try verify()
            result = try installed.map { ($0.target, try $0.produced.verifiedAfterRename(to: $0.target)) }
            try Task.checkCancellation()
            try record(result)
        }
        do {
            // A failure of COMMIT itself must be able to undo this group's own file moves.
            if let store { try store.transaction(install) }
            else { try install() }
            return result
        } catch {
            for file in installed.reversed() {
                guard (try? file.produced.verifiedAfterRename(to: file.target)) != nil else { continue }
                if let backup = file.original {
                    _ = try? fm.replaceItemAt(file.target, withItemAt: backup, options: .usingNewMetadataOnly)
                } else {
                    try? fm.trashItem(at: file.target, resultingItemURL: nil)
                }
            }
            throw error
        }
    }

    public func writeSubtitle(_ text: String, allowOverwrite: Bool = false) throws {
        try validateReadyForPublish(allowOverwrite: allowOverwrite)
        try Data(text.utf8).write(to: url, options: (!allowOverwrite || existing == nil) ? .withoutOverwriting : .atomic)
    }
}

extension MediaStamp {
    /// Staged files and their destinations share a volume. Only the path may change.
    public func verifiedAfterRename(to url: URL) throws -> MediaStamp {
        let current = try MediaStamp(url)
        guard current.device == device, current.inode == inode, current.size == size,
              current.modified == modified, current.contentDigest == contentDigest else {
            throw ExportDestination.ExportError.stagedArtifactChanged(url.lastPathComponent)
        }
        return current
    }
}
