#if OLMREADER_USE_APPLE_COMPRESSION && canImport(Compression) && canImport(zlib)
import Compression
import Foundation
import zlib

extension ZipArchive {
    static let usesAppleCompression = true

    /// The only output retained by an extraction is a checked entry. Never allocate the
    /// declared output up front. ZIP method 8 uses raw DEFLATE, without a zlib wrapper.
    func extract(_ entry: Entry, at start: Int, verifying: Bool) throws -> Data {
        let blockSize = 64 << 10
        var output = Data()
        var checksum: uLong = 0
        let damaged = ReadError.damaged(entry.path)

        func append(_ bytes: UnsafeBufferPointer<UInt8>) throws {
            guard bytes.count <= entry.size - output.count else { throw damaged }
            guard let first = bytes.baseAddress, !bytes.isEmpty else { return }
            if verifying { checksum = crc32(checksum, first, uInt(bytes.count)) }
            output.append(first, count: bytes.count)
        }

        if entry.method == 0 {
            guard entry.compressedSize == entry.size else { throw damaged }
            while output.count < entry.size {
                try checkCancellation()
                let data = try source.read(at: start + output.count, count: min(blockSize, entry.size - output.count))
                try data.withUnsafeBytes { try append($0.bindMemory(to: UInt8.self)) }
            }
        } else {
            guard entry.compressedSize > 0 else { throw damaged }
            let buffer = UnsafeMutablePointer<UInt8>.allocate(capacity: blockSize)
            defer { buffer.deallocate() }
            var stream = compression_stream(dst_ptr: buffer, dst_size: 0, src_ptr: buffer, src_size: 0, state: nil)
            guard compression_stream_init(&stream, COMPRESSION_STREAM_DECODE, COMPRESSION_ZLIB) == COMPRESSION_STATUS_OK
            else { throw damaged }
            defer { compression_stream_destroy(&stream) }
            var consumed = 0
            var finished = false
            while consumed < entry.compressedSize {
                try checkCancellation()
                // Compression may consume input ahead of the output it has returned.
                // Withhold the last byte until all earlier input has drained. An end
                // marker before that byte would leave trailing data in the ZIP entry.
                let remaining = entry.compressedSize - consumed
                let count = remaining == 1 ? 1 : min(blockSize, remaining - 1)
                let chunk = try source.read(at: start + consumed, count: count)
                consumed += count
                let last = consumed == entry.compressedSize
                try chunk.withUnsafeBytes { raw in
                    guard let input = raw.bindMemory(to: UInt8.self).baseAddress else { throw damaged }
                    stream.src_ptr = input
                    stream.src_size = count
                    repeat {
                        try checkCancellation()
                        let before = stream.src_size
                        // One extra byte detects a size mismatch even at an exact block boundary.
                        let capacity = min(blockSize - 1, entry.size - output.count) + 1
                        stream.dst_ptr = buffer
                        stream.dst_size = capacity
                        let flags = last ? Int32(COMPRESSION_STREAM_FINALIZE.rawValue) : 0
                        let status = compression_stream_process(&stream, flags)
                        let produced = capacity - stream.dst_size
                        guard status != COMPRESSION_STATUS_ERROR else { throw damaged }
                        try append(UnsafeBufferPointer(start: buffer, count: produced))
                        if status == COMPRESSION_STATUS_END {
                            guard last, stream.src_size == 0 else { throw damaged }
                            finished = true
                            break
                        }
                        if !last && stream.src_size == 0 && produced < capacity { break }
                        guard stream.src_size < before || produced > 0 else { throw damaged }
                    } while true
                }
            }
            guard finished else { throw damaged }
        }
        guard output.count == entry.size else { throw damaged }
        guard !verifying || UInt32(checksum) == entry.crc32 else { throw ReadError.wrongChecksum(entry.path) }
        return output
    }
}
#else
import Foundation
import Inflate

extension ZipArchive {
    static let usesAppleCompression = false

    func extract(_ entry: Entry, at start: Int, verifying: Bool) throws -> Data {
        let damaged = ReadError.damaged(entry.path)
        let stored = try source.read(at: start, count: entry.compressedSize)
        let contents: Data
        if entry.method == 0 {
            contents = stored
        } else {
            do {
                let result = try stored.withUnsafeBytes {
                    try Inflate.decompress($0, format: .deflate, sizeHint: min(entry.size, 64 << 10), limit: entry.size)
                }
                guard result.inputCount == stored.count else { throw damaged }
                contents = result.data
            } catch {
                throw damaged
            }
        }
        guard contents.count == entry.size else { throw damaged }
        if verifying && Inflate.crc32(contents) != entry.crc32 {
            throw ReadError.wrongChecksum(entry.path)
        }
        return contents
    }
}
#endif
