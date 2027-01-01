import Foundation
import XCTest
@testable import OlmReader

final class VisitTests: XCTestCase {
    private let path = "Local/com.microsoft.__Messages/Inbox/one.xml"

    private func message(_ title: String) -> Data {
        Data("<emails><email><OPFMessageCopySubject>\(title)</OPFMessageCopySubject></email></emails>".utf8)
    }

    func testMapAndVisitKeepTheOriginalIDForAUniquePath() throws {
        let file = try OlmFile(data: GeneratedZIP.make([(path, message("Only"))]))
        let inbox = try XCTUnwrap(file.accounts.first?.folders.first)
        let mapped = file.map(inbox) { _, id in id }
        var visited = [OlmItemID]()
        try file.visit(inbox, failed: { throw $0 }) { _, id in visited.append(id) }
        let original = OlmItemID(path: path, index: 0)
        XCTAssertEqual(mapped, [original])
        XCTAssertEqual(visited, mapped)
        XCTAssertEqual(Set(visited + mapped).count, 1)
        XCTAssertNil(try XCTUnwrap(visited.first).directoryIndex)
        XCTAssertEqual(try file.item(original).title, "Only")
    }

    func testDuplicateEntriesAndDeferredRereads() throws {
        let bytes = GeneratedZIP.make([(path, message("First")), (path, message("Last"))])
        let file = try OlmFile(data: bytes)
        let inbox = try XCTUnwrap(file.accounts.first?.folders.first)
        var ids = [OlmItemID]()
        try file.visit(inbox, failed: { throw $0 }) { _, id in ids.append(id) }
        let mapped = file.map(inbox) { item, id in (item.title, id) }
        XCTAssertEqual(mapped.map { $0.0 }, ["First", "Last"])
        XCTAssertEqual(mapped.map { $0.1 }, ids)
        XCTAssertEqual(Set(ids).count, 2)
        XCTAssertEqual(ids.compactMap(\.directoryIndex), [0, 1])
        XCTAssertEqual(try ids.map { try file.item($0).title }, ["First", "Last"])
        XCTAssertEqual(try file.item(OlmItemID(path: path, index: 0)).title, "Last")
    }

    func testFailuresAreReportedInOrder() throws {
        let xml = "<emails><email><OPFMessageCopyAttachmentList><attachment OPFAttachmentURL='missing'/></OPFMessageCopyAttachmentList></email></emails>"
        let docs = [message("A"), Data("<emails>".utf8), Data("<emails><unknown/></emails>".utf8),
                    Data(xml.utf8), message("B")]
        var bytes = GeneratedZIP.make(docs.map { (path, $0) })
        GeneratedZIP.corruptCRC(&bytes)
        let file = try OlmFile(data: bytes)
        let folder = try XCTUnwrap(file.accounts.first?.folders.first)
        var seen = [Int]()
        var errors = [OlmVisitIssue]()
        try file.visit(folder, failed: { errors.append($0) }) { _, id in
            seen.append(try XCTUnwrap(id.directoryIndex))
        }
        XCTAssertEqual(seen, [3, 4])
        XCTAssertEqual(errors.map(\.directoryIndex), [0, 1, 2, 3])
        XCTAssertEqual(errors.map(\.kind), [.problem(.unreadable(.wrongChecksum(path))), .problem(.cutShort),
                                            .unknownItem(index: 0), .problem(.missingAttachment(path: "missing"))])
    }

    func testCancellationAndCallbacksStopImmediately() async throws {
        enum Stop: Error { case now }
        let bytes = GeneratedZIP.make([(path, message("A")), (path, message("B"))])
        let file = try OlmFile(data: bytes)
        let folder = try XCTUnwrap(file.accounts.first?.folders.first)
        XCTAssertThrowsError(try file.visit(folder, failed: { throw $0 }) { _, _ in throw Stop.now }) {
            XCTAssertTrue($0 is Stop)
        }
        let task = Task { () throws -> Int in
            var visited = 0
            do {
                try file.visit(folder, failed: { throw $0 }) { _, _ in
                    visited += 1
                    withUnsafeCurrentTask { $0?.cancel() }
                }
                XCTFail("Expected cancellation")
            } catch is CancellationError {}
            return visited
        }
        let count = try await task.value
        XCTAssertEqual(count, 1)
    }

    func testURLSourceAndReplacement() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        let bytes = GeneratedZIP.make([.init(path, message("First"), deflated: true)], zip64: true)
        try bytes.write(to: url)
        let file = try OlmFile(contentsOf: url)
        XCTAssertEqual(try file.archive.contents(of: path), message("First"))
        XCTAssertEqual(file.archive.directoryData, try ZipArchive(data: bytes).directoryData)
        #if canImport(Darwin) || canImport(Glibc)
        try bytes.write(to: url, options: .atomic)
        XCTAssertThrowsError(try file.archive.contents(of: path)) { XCTAssertEqual($0 as? OlmSourceError, .changed) }
        #endif
    }

    private struct Suffix: ArchiveSource {
        let base: Int
        let bytes: Data
        let tailOnly: Bool
        var size: Int { base + bytes.count }
        func check() throws {}
        func read(at offset: Int, count: Int) throws -> Data {
            guard offset >= base, offset <= size, count >= 0, count <= size - offset,
                  !tailOnly || offset >= size - 65_557 else {
                throw OlmSourceError.unreadable
            }
            return bytes.subdata(in: offset - base..<offset - base + count)
        }
    }

    func testArchiveSizesThroughIntMax() throws {
        // Model a long prefix without allocating it, including the former 32-bit limit.
        let body = Data(repeating: 0x5A, count: 70_000)
        let files = [GeneratedZIP.File("payload", body)]
        for (size, wide) in [(1 << 30, false), (Int.max, true)] {
            let start = size - GeneratedZIP.make(files, zip64: wide).count
            let bytes = GeneratedZIP.make(files, zip64: wide, base: start)
            let source = Suffix(base: start, bytes: bytes, tailOnly: false)
            let zip = try ZipArchive(source: source, limits: nil)
            XCTAssertEqual(zip.entries.first?.headerOffset, start)
            XCTAssertEqual(try zip.contents(of: "payload", verifying: true), body)
        }
    }

    func testOnlyTheTailIsNeededToListLargeOffsets() throws {
        guard let start = Int(exactly: UInt64(4_294_968_320)) else { return }
        let bytes = GeneratedZIP.make([.init(path, Data(count: 70_000))], zip64: true, base: start)
        let zip = try ZipArchive(source: Suffix(base: start, bytes: bytes, tailOnly: true), limits: nil)
        XCTAssertEqual(zip.entries.first?.headerOffset, start)
    }
}
