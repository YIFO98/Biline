import Foundation

/// Validates both path aliases and hard links before writing a subtitle or a movie.
public struct ExportDestination {
    public let url: URL
    private let sources: [URL]
    private let existing: Identity?

    private struct Identity: Equatable {
        let volume: UInt64
        let inode: UInt64
        let modified: Date?
        let size: UInt64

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
        }

        func isSameFile(as other: Identity) -> Bool {
            volume == other.volume && inode == other.inode
        }
    }

    public enum ExportError: LocalizedError {
        case sourceCollision, notRegularFile, destinationChanged
        public var errorDescription: String? {
            switch self {
            case .sourceCollision: return "导出文件与原片或原字幕相同，请更换文件名或目录。"
            case .notRegularFile: return "不能覆盖文件夹、符号链接或特殊文件，请更换导出位置。"
            case .destinationChanged: return "导出期间目标文件已被更改，已保留现有文件。请换名重试。"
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

    func publish(_ staging: URL) throws {
        let current = try ExportDestination(url: url, protecting: sources)
        guard current.existing == existing else { throw ExportError.destinationChanged }
        if existing != nil {
            _ = try FileManager.default.replaceItemAt(url, withItemAt: staging)
        } else {
            try FileManager.default.moveItem(at: staging, to: url)
        }
    }

    public func writeSubtitle(_ text: String) throws {
        let current = try ExportDestination(url: url, protecting: sources)
        guard current.existing == existing else { throw ExportError.destinationChanged }
        try Data(text.utf8).write(to: url, options: existing == nil ? .withoutOverwriting : .atomic)
    }
}
