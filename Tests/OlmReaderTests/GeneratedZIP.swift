import Foundation

/// Small ZIP files made entirely in memory for OlmReader tests. No test reads a
/// mail archive or uses a system archiver.
enum GeneratedZIP {
    struct File {
        let name: Data
        let utf8: Bool
        let contents: Data
        let deflated: Bool
        let compressed: Data?

        init(_ path: String, _ contents: Data, deflated: Bool = false, compressed: Data? = nil) {
            self.init(name: Data(path.utf8), contents, utf8: false, deflated: deflated, compressed: compressed)
        }

        init(name: Data, _ contents: Data, utf8: Bool, deflated: Bool = false, compressed: Data? = nil) {
            self.name = name
            self.utf8 = utf8
            self.contents = contents
            self.deflated = deflated || compressed != nil
            self.compressed = compressed
        }
    }

    /// A conventional ZIP with stored entries. Duplicate paths are retained in
    /// directory order so reader compatibility can be tested.
    static func make(_ files: [(String, Data)]) -> Data {
        make(files.map { File($0.0, $0.1) })
    }

    /// Uses raw DEFLATE stored blocks for entries marked `deflated`. Splitting
    /// the input makes a valid multi-block DEFLATE stream without a compressor.
    static func make(_ files: [File], zip64: Bool = false, base: Int = 0, encrypted: Bool = false) -> Data {
        var local = Data()
        var directory = Data()
        for file in files {
            let name = file.name
            let flags: UInt16 = (encrypted ? 1 : 0) | (file.utf8 ? 0x0800 : 0)
            let compressed = file.compressed ?? (file.deflated ? rawDeflate(file.contents) : file.contents)
            let crc = crc32(file.contents)
            let offset = base + local.count
            append32(0x0403_4B50, to: &local)
            append16(zip64 ? 45 : 20, to: &local)
            append16(flags, to: &local)
            append16(file.deflated ? 8 : 0, to: &local)
            append32(0, to: &local)
            append32(crc, to: &local)
            append32(zip64 ? .max : UInt32(compressed.count), to: &local)
            append32(zip64 ? .max : UInt32(file.contents.count), to: &local)
            append16(UInt16(name.count), to: &local)
            let localExtra = zip64 ? zip64Extra([UInt64(file.contents.count), UInt64(compressed.count)]) : Data()
            append16(UInt16(localExtra.count), to: &local)
            local += name + localExtra + compressed

            append32(0x0201_4B50, to: &directory)
            append16(zip64 ? 45 : 20, to: &directory)
            append16(zip64 ? 45 : 20, to: &directory)
            append16(flags, to: &directory)
            append16(file.deflated ? 8 : 0, to: &directory)
            append32(0, to: &directory)
            append32(crc, to: &directory)
            append32(zip64 ? .max : UInt32(compressed.count), to: &directory)
            append32(zip64 ? .max : UInt32(file.contents.count), to: &directory)
            append16(UInt16(name.count), to: &directory)
            let centralExtra = zip64 ? zip64Extra([UInt64(file.contents.count), UInt64(compressed.count), UInt64(offset)]) : Data()
            append16(UInt16(centralExtra.count), to: &directory)
            append16(0, to: &directory)
            append16(0, to: &directory)
            append16(0, to: &directory)
            append32(0, to: &directory)
            append32(zip64 ? .max : UInt32(offset), to: &directory)
            directory += name + centralExtra
        }
        let directoryOffset = base + local.count
        var archive = local + directory
        if zip64 {
            let record = base + archive.count
            append32(0x0606_4B50, to: &archive)
            append64(44, to: &archive)
            append16(45, to: &archive)
            append16(45, to: &archive)
            append32(0, to: &archive)
            append32(0, to: &archive)
            append64(UInt64(files.count), to: &archive)
            append64(UInt64(files.count), to: &archive)
            append64(UInt64(directory.count), to: &archive)
            append64(UInt64(directoryOffset), to: &archive)
            append32(0x0706_4B50, to: &archive)
            append32(0, to: &archive)
            append64(UInt64(record), to: &archive)
            append32(1, to: &archive)
        }
        append32(0x0605_4B50, to: &archive)
        // As Outlook writes it: the ZIP64 record has the disks' numbers too.
        append16(zip64 ? .max : 0, to: &archive)
        append16(zip64 ? .max : 0, to: &archive)
        append16(zip64 ? .max : UInt16(files.count), to: &archive)
        append16(zip64 ? .max : UInt16(files.count), to: &archive)
        append32(zip64 ? .max : UInt32(directory.count), to: &archive)
        append32(zip64 ? .max : UInt32(directoryOffset), to: &archive)
        append16(0, to: &archive)
        return archive
    }

    static func corruptCRC(_ archive: inout Data, entry: Int = 0) {
        var found = -1
        for offset in archive.indices.dropLast(3) where word(at: offset, in: archive) == 0x0201_4B50 {
            found += 1
            if found == entry { archive[offset + 16] ^= 0xFF; return }
        }
        preconditionFailure("missing central directory entry")
    }

    static func setDeclaredSize(_ size: UInt32, in archive: inout Data, entry: Int = 0) {
        var found = -1
        for offset in archive.indices.dropLast(3) where word(at: offset, in: archive) == 0x0201_4B50 {
            found += 1
            if found == entry {
                archive.replaceSubrange(offset + 24..<offset + 28,
                                        with: [UInt8(truncatingIfNeeded: size), UInt8(truncatingIfNeeded: size >> 8),
                                               UInt8(truncatingIfNeeded: size >> 16), UInt8(truncatingIfNeeded: size >> 24)])
                return
            }
        }
        preconditionFailure("missing central directory entry")
    }

    static func setDirectoryCount(_ count: UInt16, in archive: inout Data) {
        guard let end = archive.indices.dropLast(3).last(where: { word(at: $0, in: archive) == 0x0605_4B50 }) else {
            preconditionFailure("missing end of central directory")
        }
        for offset in [end + 8, end + 10] {
            archive.replaceSubrange(offset..<offset + 2,
                                    with: [UInt8(truncatingIfNeeded: count), UInt8(truncatingIfNeeded: count >> 8)])
        }
    }

    private static func rawDeflate(_ input: Data) -> Data {
        var output = Data()
        if input.isEmpty { return Data([1, 0, 0, 255, 255]) }
        var offset = 0
        while offset < input.count {
            let count = min(0xFFFF, input.count - offset)
            output.append(offset + count == input.count ? 1 : 0)
            append16(UInt16(count), to: &output)
            append16(UInt16(~UInt16(count)), to: &output)
            output += input[offset..<offset + count]
            offset += count
        }
        return output
    }

    private static func zip64Extra(_ values: [UInt64]) -> Data {
        var data = Data()
        append16(1, to: &data)
        append16(UInt16(values.count * 8), to: &data)
        for value in values { append64(value, to: &data) }
        return data
    }

    private static func append16(_ value: UInt16, to data: inout Data) {
        data += [UInt8(truncatingIfNeeded: value), UInt8(truncatingIfNeeded: value >> 8)]
    }
    private static func append32(_ value: UInt32, to data: inout Data) {
        data += [UInt8(truncatingIfNeeded: value), UInt8(truncatingIfNeeded: value >> 8),
                 UInt8(truncatingIfNeeded: value >> 16), UInt8(truncatingIfNeeded: value >> 24)]
    }
    private static func append64(_ value: UInt64, to data: inout Data) {
        append32(UInt32(truncatingIfNeeded: value), to: &data)
        append32(UInt32(truncatingIfNeeded: value >> 32), to: &data)
    }
    private static func word(at offset: Int, in data: Data) -> UInt32 {
        UInt32(data[offset]) | UInt32(data[offset + 1]) << 8 | UInt32(data[offset + 2]) << 16 | UInt32(data[offset + 3]) << 24
    }
    private static func crc32(_ data: Data) -> UInt32 {
        var crc: UInt32 = .max
        for byte in data {
            crc ^= UInt32(byte)
            for _ in 0..<8 { crc = crc & 1 == 0 ? crc >> 1 : 0xEDB8_8320 ^ (crc >> 1) }
        }
        return ~crc
    }
}
