//
//  ZipArchive.swift
//  OlmReader
//

import Foundation

/// The files in a ZIP archive, read one at a time.
///
/// Files that are stored or deflated can be read, in archives of any size, including ZIP64 archives. Nothing is extracted to
/// disk.
public struct ZipArchive: Sendable {
    /// A file or folder in an archive, from the archive's central directory.
    public struct Entry: Sendable, Hashable {
        /// The path, with "/" between folders. A folder's ends with "/".
        public let path: String
        /// Compare the original bytes even when the displayed name needed decoding.
        let nameBytes: Data
        var hasRepeatedPath = false
        /// The size of the contents in bytes.
        public let size: Int
        /// The size of the contents as they are in the archive.
        public let compressedSize: Int
        /// The CRC-32 of the contents.
        public let crc32: UInt32
        /// How the contents are compressed: 0 if they're stored as they are, 8 if they're deflated.
        public let method: UInt16
        public let isEncrypted: Bool
        /// The date and time in the archive, in MS-DOS format: the date in the upper 16 bits. ZIP doesn't say in which time zone.
        public let dosDateTime: UInt32
        /// Where the entry's local header starts in the archive.
        public let headerOffset: Int

        public var isFolder: Bool {
            return path.utf8.last == UInt8(ascii: "/")
        }
    }

    public enum ReadError: Error, Sendable, Hashable {
        /// The data has no end of central directory record, or its central directory can't be read.
        case notAnArchive
        /// The archive has no file with this path.
        case missing(String)
        case encrypted(String)
        case unsupportedMethod(String, UInt16)
        /// The file's data isn't where the archive says it is, or can't be decompressed.
        case damaged(String)
        /// The contents don't have the CRC-32 the archive gives.
        case wrongChecksum(String)
        case tooLarge(String)
    }

    let source: any ArchiveSource
    public let limits: OlmLimits?
    private let budget: ArchiveBudget?
    /// The entries, in the order the central directory lists them.
    public let entries: [Entry]
    private let positions: [String: Int]
    private let directoryStart: Int
    /// The raw central directory, retained for archive comparison.
    public let directoryData: Data

    public init(contentsOf url: URL) throws {
        try self.init(contentsOf: url, limits: nil)
    }

    public init(contentsOf url: URL, limits: OlmLimits?) throws {
        #if canImport(Darwin) || canImport(Glibc)
        try self.init(source: ArchiveFile(url, noFollow: limits != nil), limits: limits)
        #else
        try self.init(data: Data(contentsOf: url), limits: limits)
        #endif
    }

    public init(data: Data) throws {
        try self.init(data: data, limits: nil)
    }

    public init(data: Data, limits: OlmLimits?) throws {
        try self.init(source: ArchiveBytes(data: data), limits: limits)
    }

    init(source: any ArchiveSource, limits: OlmLimits?) throws {
        try source.check()
        let directory = try Self.findDirectory(in: source)
        if let limits {
            guard directory.range.count <= limits.maxDirectoryBytes, directory.count <= limits.maxEntries
            else { throw OlmLimitError.directory }
        }
        self.source = source
        self.limits = limits
        self.budget = limits.map { ArchiveBudget($0.maxTotalBytes) }
        directoryStart = directory.range.lowerBound
        directoryData = try source.read(at: directoryStart, count: directory.range.count)
        (entries, positions) = try Self.readEntries(in: directoryData, before: directoryStart,
                                                   count: directory.count, limits: limits)
        try source.check()
    }

    /// Path lookup keeps the last occurrence. The ordered entries retain duplicates.
    public subscript(path: String) -> Entry? {
        return positions[path].map { entries[$0] }
    }

    /// The caller can lower the entry ceiling. With archive limits, verification is mandatory.
    public func contents(of entry: Entry, limit: Int = .max, verifying: Bool = false) throws -> Data {
        try source.check()
        let damaged = ReadError.damaged(entry.path)
        guard !entry.isEncrypted else { throw ReadError.encrypted(entry.path) }
        guard entry.size <= min(limit, limits?.maxEntryBytes ?? .max),
              entry.compressedSize <= (limits?.maxCompressedBytes ?? .max)
        else { throw ReadError.tooLarge(entry.path) }
        guard entry.headerOffset <= directoryStart - 30 else { throw damaged }
        let header = try source.read(at: entry.headerOffset, count: 30)
        guard header.uint32(at: 0) == 0x0403_4B50, header.uint16(at: 8) == entry.method,
              let flags = header.uint16(at: 6), let nameLength = header.uint16(at: 26),
              let extraLength = header.uint16(at: 28) else { throw damaged }
        guard flags & 1 == 0 else { throw ReadError.encrypted(entry.path) }
        let nameStart = entry.headerOffset + 30
        let fieldLength = Int(nameLength) + Int(extraLength)
        guard fieldLength <= directoryStart - nameStart else { throw damaged }
        let start = nameStart + fieldLength
        guard entry.compressedSize <= directoryStart - start,
              nameLength == entry.nameBytes.count,
              try source.read(at: nameStart, count: Int(nameLength)) == entry.nameBytes
        else { throw damaged }
        guard entry.method == 0 || entry.method == 8 else {
            throw ReadError.unsupportedMethod(entry.path, entry.method)
        }

        // Reserve before extraction. A failed checksum still costs work.
        try budget?.reserve(entry.size)
        let contents = try extract(entry, at: start, verifying: verifying || limits != nil)
        try source.check()
        return contents
    }

    /// The contents of the file with a path. See `contents(of:limit:verifying:)`.
    public func contents(of path: String, limit: Int = .max, verifying: Bool = false) throws -> Data {
        guard let entry = self[path] else {
            throw ReadError.missing(path)
        }
        return try contents(of: entry, limit: limit, verifying: verifying)
    }

    // MARK: Central directory

    private static func findDirectory(in source: any ArchiveSource) throws -> (range: Range<Int>, count: Int) {
        // One bounded tail read covers even the longest legal archive comment.
        let length = min(source.size, 22 + 0xFFFF)
        guard length >= 22 else { throw ReadError.notAnArchive }
        let base = source.size - length
        let data = try source.read(at: base, count: length)
        let last = length - 22
        guard let end = stride(from: last, through: 0, by: -1).first(where: {
            data.uint32(at: $0) == 0x0605_4B50 && data.uint16(at: $0 + 20) == UInt16(last - $0)
        }), let disk = data.uint16(at: end + 4), let directoryDisk = data.uint16(at: end + 6),
              let diskCount = data.uint16(at: end + 8), let count = data.uint16(at: end + 10),
              let size = data.uint32(at: end + 12), let offset = data.uint32(at: end + 16)
        else { throw ReadError.notAnArchive }

        // Outlook writes a ZIP64 record even for a small archive, and all ones for every number here, the disks' too.
        let locator = base + end - 20
        if locator >= 0 {
            let bytes = try source.read(at: locator, count: 20)
            if bytes.uint32(at: 0) == 0x0706_4B50 {
                guard bytes.uint32(at: 4) == 0, bytes.uint32(at: 16) == 1,
                      let record = bytes.int64(at: 8), record <= locator - 56 else { throw ReadError.notAnArchive }
                let wide = try source.read(at: record, count: 56)
                guard wide.uint32(at: 0) == 0x0606_4B50, wide.int64(at: 4) == locator - record - 12,
                      wide.uint32(at: 16) == 0, wide.uint32(at: 20) == 0,
                      let n = wide.int64(at: 32), wide.int64(at: 24) == n,
                      let length = wide.int64(at: 40), let start = wide.int64(at: 48),
                      start <= record, length == record - start,
                      disk == 0 || disk == .max, directoryDisk == 0 || directoryDisk == .max,
                      (count == .max || count == n), (diskCount == .max || diskCount == n),
                      (size == .max || size == length), (offset == .max || offset == start)
                else { throw ReadError.notAnArchive }
                return (start..<record, n)
            }
        }
        guard let start = Int(exactly: offset), let length = Int(exactly: size),
              disk == 0, directoryDisk == 0, diskCount == count, start <= base + end, length == base + end - start else {
            throw ReadError.notAnArchive
        }
        return (start..<base + end, Int(count))
    }

    private static func readEntries(in data: Data, before directoryStart: Int, count: Int,
                                    limits: OlmLimits?) throws -> ([Entry], [String: Int]) {
        guard count <= data.count / 46 else { throw ReadError.notAnArchive }
        var entries = [Entry]()
        var positions = [String: Int]()
        var position = 0
        while position < data.count {
            try checkCancellation()
            guard entries.count < count, data.count - position >= 46 else { throw ReadError.notAnArchive }
            let p = position
            guard data.uint32(at: p) == 0x0201_4B50, let flags = data.uint16(at: p + 8),
                  let method = data.uint16(at: p + 10), let time = data.uint32(at: p + 12),
                  let crc = data.uint32(at: p + 16), let packed = data.uint32(at: p + 20),
                  let unpacked = data.uint32(at: p + 24), let nameLength = data.uint16(at: p + 28),
                  let extraLength = data.uint16(at: p + 30), let comment = data.uint16(at: p + 32),
                  data.uint16(at: p + 34) == 0, let local = data.uint32(at: p + 42), nameLength > 0
            else { throw ReadError.notAnArchive }
            let length = 46 + Int(nameLength) + Int(extraLength) + Int(comment)
            guard length <= data.count - position else { throw ReadError.notAnArchive }
            let start = position + 46
            let name = start..<start + Int(nameLength)
            let extra = name.upperBound..<name.upperBound + Int(extraLength)
            let nameBytes = data[name]
            let path = try decodeName(nameBytes, flags: flags)
            if limits != nil && flags & 1 != 0 { throw ReadError.encrypted(path) }

            // Sentinel fields consume ZIP64 values in this order. Never omit a damaged entry.
            var wide = try zip64Values(in: data, range: extra)[...]
            func value(_ narrow: UInt32) throws -> Int {
                if narrow != .max {
                    guard let value = Int(exactly: narrow) else { throw ReadError.notAnArchive }
                    return value
                }
                guard !wide.isEmpty else { throw ReadError.notAnArchive }
                return wide.removeFirst()
            }
            let size = try value(unpacked)
            let compressedSize = try value(packed)
            let headerOffset = try value(local)
            guard headerOffset <= directoryStart - 30 else { throw ReadError.notAnArchive }
            // Mark the first occurrence as well as each later one, even for identical contents.
            let previous = positions.updateValue(entries.count, forKey: path)
            if let previous { entries[previous].hasRepeatedPath = true }
            entries.append(Entry(path: path, nameBytes: nameBytes, hasRepeatedPath: previous != nil,
                                 size: size, compressedSize: compressedSize,
                                 crc32: crc, method: method, isEncrypted: flags & 1 != 0,
                                 dosDateTime: time, headerOffset: headerOffset))
            position += length
        }
        guard entries.count == count else { throw ReadError.notAnArchive }
        return (entries, positions)
    }

    private static func zip64Values(in data: Data, range: Range<Int>) throws -> [Int] {
        var position = range.lowerBound
        while position < range.upperBound {
            guard range.upperBound - position >= 4, let id = data.uint16(at: position),
                  let size = data.uint16(at: position + 2) else { throw ReadError.notAnArchive }
            let payload = position + 4
            guard Int(size) <= range.upperBound - payload else { throw ReadError.notAnArchive }
            let end = payload + Int(size)
            if id == 1 {
                return try stride(from: payload, through: end - 8, by: 8).prefix(3).map {
                    guard let value = data.int64(at: $0) else { throw ReadError.notAnArchive }
                    return value
                }
            }
            position = end
        }
        return []
    }
}

private extension Data {
    func uint16(at offset: Int) -> UInt16? {
        guard offset >= 0, offset <= count - 2 else {
            return nil
        }
        return UInt16(self[offset]) | UInt16(self[offset + 1]) << 8
    }

    func uint32(at offset: Int) -> UInt32? {
        guard let low = uint16(at: offset), let high = uint16(at: offset + 2) else {
            return nil
        }
        return UInt32(low) | UInt32(high) << 16
    }

    /// A ZIP64 value representable on this platform. Callers check lengths against the remaining bytes.
    func int64(at offset: Int) -> Int? {
        guard let low = uint32(at: offset), let high = uint32(at: offset + 4),
              let value = Int(exactly: UInt64(low) | UInt64(high) << 32) else {
            return nil
        }
        return value
    }
}
