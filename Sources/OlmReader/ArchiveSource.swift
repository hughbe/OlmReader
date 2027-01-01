import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// File access failed, or the open file no longer matches its original identity.
public enum OlmSourceError: Error, Sendable, Equatable {
    case unreadable, changed
}

func checkCancellation() throws {
    if #available(macOS 10.15, iOS 13, watchOS 6, tvOS 13, *) {
        try Task.checkCancellation()
    }
}

protocol ArchiveSource: Sendable {
    var size: Int { get }
    func read(at offset: Int, count: Int) throws -> Data
    func check() throws
}

struct ArchiveBytes: ArchiveSource {
    let data: Data
    var size: Int { data.count }

    func check() throws { try checkCancellation() }

    func read(at offset: Int, count: Int) throws -> Data {
        try check()
        guard offset >= 0, count >= 0, offset <= size, count <= size - offset else {
            throw ZipArchive.ReadError.notAnArchive
        }
        let start = data.startIndex + offset
        return Data(data[start..<start + count])
    }
}

#if canImport(Darwin) || canImport(Glibc)
/// One read-only descriptor for the lifetime of the archive. All reads use explicit offsets.
final class ArchiveFile: ArchiveSource {
    private struct Identity: Equatable, Sendable {
        let device: dev_t
        let inode: ino_t
        let bytes: off_t
        let seconds: Int
        let nanoseconds: Int

        init(_ info: stat) {
            device = info.st_dev
            inode = info.st_ino
            bytes = info.st_size
            #if canImport(Darwin)
            seconds = info.st_mtimespec.tv_sec
            nanoseconds = info.st_mtimespec.tv_nsec
            #else
            seconds = info.st_mtim.tv_sec
            nanoseconds = info.st_mtim.tv_nsec
            #endif
        }
    }

    private let path: [CChar]
    private let fd: Int32
    private let noFollow: Bool
    private let initial: Identity
    let size: Int

    init(_ url: URL, noFollow: Bool) throws {
        try checkCancellation()
        // Keep the exact nul-terminated bytes for later identity checks.
        guard url.isFileURL, let path = url.withUnsafeFileSystemRepresentation({ bytes -> [CChar]? in
            guard let bytes else { return nil }
            return Array(UnsafeBufferPointer(start: bytes, count: strlen(bytes) + 1))
        }) else { throw OlmSourceError.unreadable }
        let handle = open(path, O_RDONLY | O_CLOEXEC | O_NONBLOCK | (noFollow ? O_NOFOLLOW : 0))
        guard handle >= 0 else { throw OlmSourceError.unreadable }
        var info = stat()
        guard fstat(handle, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_size >= 0, let size = Int(exactly: info.st_size) else {
            close(handle)
            throw OlmSourceError.unreadable
        }
        self.size = size
        initial = Identity(info)
        self.path = path
        self.noFollow = noFollow
        fd = handle
    }

    deinit { close(fd) }

    func check() throws {
        try checkCancellation()
        var info = stat()
        guard fstat(fd, &info) == 0, initial == Identity(info),
              fstatat(AT_FDCWD, path, &info, noFollow ? AT_SYMLINK_NOFOLLOW : 0) == 0,
              initial == Identity(info) else { throw OlmSourceError.changed }
    }

    func read(at offset: Int, count: Int) throws -> Data {
        guard offset >= 0, count >= 0, offset <= size, count <= size - offset else {
            throw ZipArchive.ReadError.notAnArchive
        }
        try checkCancellation()
        var bytes = Data(count: count)
        try bytes.withUnsafeMutableBytes { buffer in
            var done = 0
            while done < count {
                try checkCancellation()
                let n = pread(fd, buffer.baseAddress! + done, min(64 << 10, count - done), off_t(offset + done))
                if n < 0, errno == EINTR { continue }
                guard n > 0 else {
                    try check()
                    throw OlmSourceError.unreadable
                }
                done += n
            }
        }
        return bytes
    }
}
#endif
