//
//  ZipArchive.swift
//  OlmReader
//

import Foundation
import Inflate

/// The files in a ZIP archive, read one at a time.
///
/// Files that are stored or deflated can be read, in archives of any size, including ZIP64 archives. Nothing is extracted to
/// disk. A stored file's contents are a slice of the archive's data, so they aren't copied.
public struct ZipArchive: Sendable {
    /// A file or folder in an archive, from the archive's central directory.
    public struct Entry: Sendable, Hashable {
        /// The path, with "/" between folders. A folder's ends with "/".
        public let path: String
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

    private let data: Data
    /// The entries, in the order the central directory lists them.
    public let entries: [Entry]
    private let positions: [String: Int]
    private let directory: Range<Int>

    /// Opens an archive. The file is mapped into memory where that's possible, so opening a large one doesn't read all of it.
    public init(contentsOf url: URL) throws {
        try self.init(data: Data(contentsOf: url, options: .mappedIfSafe))
    }

    public init(data: Data) throws {
        // A slice's indices don't start at 0.
        let data = data.startIndex == 0 ? data : Data(data)
        guard let directory = ZipArchive.findDirectory(in: data) else {
            throw ReadError.notAnArchive
        }
        self.data = data
        self.directory = directory.range
        entries = ZipArchive.readEntries(in: data, range: directory.range, count: directory.count)
        // The last of several files with one path is the one that other programs extract.
        positions = Dictionary(entries.enumerated().map { ($0.element.path, $0.offset) }, uniquingKeysWith: { $1 })
    }

    /// The central directory's bytes. They have every file's path, size and CRC-32, so two archives with the same directory
    /// have the same files.
    public var directoryData: Data {
        return data[directory]
    }

    /// The file or folder with a path, or nil if there's none.
    public subscript(path: String) -> Entry? {
        return positions[path].map { entries[$0] }
    }

    /// A file's contents.
    ///
    /// - Parameters:
    ///   - entry: One of the archive's `entries`.
    ///   - limit: The most bytes to return. A larger file throws `ReadError.tooLarge`.
    ///   - verifying: Whether to check the contents against the CRC-32 in the archive.
    public func contents(of entry: Entry, limit: Int = .max, verifying: Bool = false) throws -> Data {
        guard !entry.isEncrypted else {
            throw ReadError.encrypted(entry.path)
        }
        guard entry.size <= limit else {
            throw ReadError.tooLarge(entry.path)
        }
        // The local header repeats the name, and its lengths can differ from the ones in the central directory.
        guard data.uint32(at: entry.headerOffset) == 0x0403_4B50,
              let nameLength = data.uint16(at: entry.headerOffset + 26), let extraLength = data.uint16(at: entry.headerOffset + 28) else {
            throw ReadError.damaged(entry.path)
        }
        let start = entry.headerOffset + 30 + Int(nameLength) + Int(extraLength)
        guard start <= data.count, entry.compressedSize <= data.count - start else {
            throw ReadError.damaged(entry.path)
        }

        let stored = data[start..<start + entry.compressedSize]
        let contents: Data
        switch entry.method {
        case 0:
            contents = stored
        case 8:
            do {
                // The size in the directory can be wrong, so the limit is checked again while the data is decompressed. For
                // the same reason a large size isn't allocated before there's data to fill it.
                contents = try Inflate.deflate(stored, sizeHint: min(entry.size, stored.count * 8), limit: limit)
            } catch InflateError.outputLimitExceeded {
                throw ReadError.tooLarge(entry.path)
            } catch {
                throw ReadError.damaged(entry.path)
            }
        default:
            throw ReadError.unsupportedMethod(entry.path, entry.method)
        }
        if verifying && Inflate.crc32(contents) != entry.crc32 {
            throw ReadError.wrongChecksum(entry.path)
        }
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

    private static func findDirectory(in data: Data) -> (range: Range<Int>, count: Int)? {
        // The end of central directory record is 22 bytes, followed by a comment of up to 65,535 bytes.
        let last = data.count - 22
        guard last >= 0,
              let end = stride(from: last, through: max(0, last - 0xFFFF), by: -1).first(where: { data.uint32(at: $0) == 0x0605_4B50 }),
              let count = data.uint16(at: end + 10), let size = data.uint32(at: end + 12), let offset = data.uint32(at: end + 16) else {
            return nil
        }

        // A value that doesn't fit is all ones here, and is in the ZIP64 record. A locator 20 bytes before this one says where that is.
        if count == .max || size == .max || offset == .max, data.uint32(at: end - 20) == 0x0706_4B50,
           let record = data.int64(at: end - 12), data.uint32(at: record) == 0x0606_4B50,
           let count = data.int64(at: record + 32), let size = data.int64(at: record + 40), let offset = data.int64(at: record + 48) {
            guard offset <= data.count, size <= data.count - offset else {
                return nil
            }
            return (offset..<offset + size, count)
        }
        guard let offset = Int(exactly: offset), let size = Int(exactly: size), offset <= data.count, size <= data.count - offset else {
            return nil
        }
        return (offset..<offset + size, Int(count))
    }

    private static func readEntries(in data: Data, range: Range<Int>, count: Int) -> [Entry] {
        var entries: [Entry] = []
        // An entry is at least 46 bytes, so a count that's too high for the directory isn't allocated.
        entries.reserveCapacity(min(count, range.count / 46))
        var position = range.lowerBound
        while entries.count < count, position + 46 <= range.upperBound, data.uint32(at: position) == 0x0201_4B50,
              let flags = data.uint16(at: position + 8), let method = data.uint16(at: position + 10),
              let time = data.uint32(at: position + 12), let crc32 = data.uint32(at: position + 16),
              let compressed32 = data.uint32(at: position + 20), let size32 = data.uint32(at: position + 24),
              let nameLength = data.uint16(at: position + 28), let extraLength = data.uint16(at: position + 30),
              let commentLength = data.uint16(at: position + 32), let offset32 = data.uint32(at: position + 42) {
            let name = position + 46..<position + 46 + Int(nameLength)
            let extra = name.upperBound..<name.upperBound + Int(extraLength)
            guard extra.upperBound <= range.upperBound else {
                break
            }

            // The ZIP64 extra field has the values that are all ones in the entry, in this order.
            var wide = ZipArchive.zip64Values(in: data, range: extra)[...]
            func value(_ narrow: UInt32) -> Int? {
                return narrow == .max && !wide.isEmpty ? wide.removeFirst() : Int(exactly: narrow)
            }
            if let size = value(size32), let compressedSize = value(compressed32), let headerOffset = value(offset32) {
                entries.append(Entry(path: String(decoding: data[name], as: UTF8.self), size: size, compressedSize: compressedSize,
                                     crc32: crc32, method: method, isEncrypted: flags & 1 != 0,
                                     dosDateTime: time, headerOffset: headerOffset))
            }
            position = extra.upperBound + Int(commentLength)
        }
        return entries
    }

    private static func zip64Values(in data: Data, range: Range<Int>) -> [Int] {
        var position = range.lowerBound
        while position + 4 <= range.upperBound, let id = data.uint16(at: position), let size = data.uint16(at: position + 2) {
            let end = min(position + 4 + Int(size), range.upperBound)
            if id == 1 {
                return stride(from: position + 4, through: end - 8, by: 8).prefix(3).map { data.int64(at: $0) ?? .max }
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

    /// A 64-bit value that can be an offset in this data. Offsets are added to, so one near `Int.max` isn't returned.
    func int64(at offset: Int) -> Int? {
        guard let low = uint32(at: offset), let high = uint32(at: offset + 4),
              let value = Int(exactly: UInt64(low) | UInt64(high) << 32), value <= Int.max / 2 else {
            return nil
        }
        return value
    }
}
