import Foundation

/// Caller-selected limits for opening and reading an archive. Supplying limits
/// also enables CRC verification on every read, including deferred attachments.
public struct OlmLimits: Sendable {
    public var maxDirectoryBytes: Int
    public var maxEntries: Int
    public var maxEntryBytes: Int
    public var maxCompressedBytes: Int
    public var maxTotalBytes: Int
    public var maxFolders: Int
    public var maxPathComponents: Int
    public var maxXMLNodes: Int
    public var maxAttachments: Int

    /// The total is cumulative for one open archive. Repeated reads count again.
    /// The compressed size limit defaults to the entry limit.
    public init(maxDirectoryBytes: Int, maxEntries: Int, maxEntryBytes: Int, maxTotalBytes: Int,
                maxCompressedBytes: Int? = nil, maxFolders: Int = 50_000, maxPathComponents: Int = 64,
                maxXMLNodes: Int = 100_000, maxAttachments: Int = 200) {
        self.maxDirectoryBytes = maxDirectoryBytes
        self.maxEntries = maxEntries
        self.maxEntryBytes = maxEntryBytes
        self.maxCompressedBytes = maxCompressedBytes ?? maxEntryBytes
        self.maxTotalBytes = maxTotalBytes
        self.maxFolders = maxFolders
        self.maxPathComponents = maxPathComponents
        self.maxXMLNodes = maxXMLNodes
        self.maxAttachments = maxAttachments
    }
}

/// An archive-wide or document limit. Individual member limits use ZipArchive.ReadError.tooLarge.
public enum OlmLimitError: Error, Sendable, Equatable {
    case directory, total, folders, xml, attachments
}

/// All copies of the archive share this counter, including concurrent map operations.
final class ArchiveBudget: @unchecked Sendable {
    private let lock = NSLock()
    private var remaining: Int

    init(_ bytes: Int) {
        remaining = bytes
    }

    func reserve(_ count: Int) throws {
        lock.lock()
        defer { lock.unlock() }
        guard count >= 0, count <= remaining else { throw OlmLimitError.total }
        remaining -= count
    }
}
