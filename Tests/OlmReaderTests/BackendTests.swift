import Foundation
import XCTest
@testable import OlmReader

final class BackendTests: XCTestCase {
    func testBackendSelection() {
        #if OLMREADER_USE_APPLE_COMPRESSION && canImport(Darwin)
        XCTAssertTrue(ZipArchive.usesAppleCompression)
        #else
        XCTAssertFalse(ZipArchive.usesAppleCompression)
        #endif
    }

    func testEmptyAndMultiBlockReads() throws {
        struct Source: ArchiveSource {
            let bytes: Data
            var size: Int { bytes.count }
            func check() throws {}
            func read(at offset: Int, count: Int) throws -> Data {
                if ZipArchive.usesAppleCompression {
                    // The ZIP tail can include a 65,535-byte comment and its 22-byte footer.
                    XCTAssertLessThanOrEqual(count, 65_557)
                }
                return bytes.subdata(in: offset..<offset + count)
            }
        }
        let expected = Data((0..<175_000).map { UInt8(truncatingIfNeeded: $0) })
        for compressed in [false, true] {
            let data = GeneratedZIP.make([.init("empty", Data(), deflated: compressed),
                                          .init("large", expected, deflated: compressed)], zip64: true)
            let zip = try ZipArchive(source: Source(bytes: data), limits: nil)
            XCTAssertTrue(try zip.contents(of: "empty", verifying: true).isEmpty)
            XCTAssertEqual(try zip.contents(of: "large", verifying: true), expected)
        }
    }
}
