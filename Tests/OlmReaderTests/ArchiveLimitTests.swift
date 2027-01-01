import Foundation
import XCTest
@testable import OlmReader

final class ArchiveLimitTests: XCTestCase {
    func testLegacyZIPNames() throws {
        let name = Data("Caf".utf8) + Data([0x82]) + Data("/one.xml".utf8)
        let body = Data("message".utf8)
        let plain = Data("plain".utf8)
        let files = [GeneratedZIP.File(name: name, body, utf8: false), .init("two.xml", plain)]
        var data = GeneratedZIP.make(files)
        let zip = try ZipArchive(data: data)
        XCTAssertEqual(try zip.contents(of: "Café/one.xml"), body)
        XCTAssertEqual(try zip.contents(of: "two.xml"), plain)

        // Only the local name changes. It must still agree with the directory.
        data[30 + 3] = 0x81
        let changed = try ZipArchive(data: data)
        XCTAssertThrowsError(try changed.contents(of: "Café/one.xml"))
        XCTAssertEqual(try changed.contents(of: "two.xml"), plain)
        let flagged = GeneratedZIP.make([.init(name: name, body, utf8: true)])
        XCTAssertThrowsError(try ZipArchive(data: flagged))
    }

    func testUnflaggedAndFlaggedUTF8Names() throws {
        let name = "Café/東京.xml"
        for flag in [false, true] {
            let data = GeneratedZIP.make([.init(name: Data(name.utf8), Data([1]), utf8: flag)])
            let zip = try ZipArchive(data: data)
            XCTAssertEqual(try zip.contents(of: name), Data([1]))
        }
    }

    private let path = "Local/com.microsoft.__Messages/Inbox/one.xml"
    private var limits: OlmLimits {
        OlmLimits(maxDirectoryBytes: 65_536, maxEntries: 10, maxEntryBytes: 256 << 10, maxTotalBytes: 512 << 10)
    }

    func testDirectoryAndZIP64Counts() throws {
        let files = [GeneratedZIP.File("a", Data()), .init("b", Data())]
        for wide in [false, true] {
            let data = GeneratedZIP.make(files, zip64: wide)
            let zip = try ZipArchive(data: data, limits: limits)
            XCTAssertEqual(zip.entries.map(\.path), ["a", "b"])
            var small = limits
            small.maxEntries = 1
            XCTAssertThrowsError(try ZipArchive(data: data, limits: small))
            small = limits
            small.maxDirectoryBytes = zip.directoryData.count - 1
            XCTAssertThrowsError(try ZipArchive(data: data, limits: small))
            for count: UInt16 in [1, 3] {
                var changed = data
                GeneratedZIP.setDirectoryCount(count, in: &changed)
                XCTAssertThrowsError(try ZipArchive(data: changed))
            }
        }
    }

    /// Outlook writes all ones for the disks' numbers, other programs 0. Any other number is an archive in several files.
    func testDiskNumbers() throws {
        for wide in [false, true] {
            for disk: UInt8 in [0, 1, 0xFF] {
                var data = GeneratedZIP.make([.init("a", Data([1]))], zip64: wide)
                let start = data.count - 22 + 4
                data.replaceSubrange(start..<start + 4, with: Array(repeating: disk, count: 4))
                if disk == 0 || (wide && disk == 0xFF) {
                    XCTAssertEqual(try ZipArchive(data: data).contents(of: "a"), Data([1]))
                } else {
                    XCTAssertThrowsError(try ZipArchive(data: data))
                }
            }
        }
    }

    func testVerificationAndSharedBudget() throws {
        for deflated in [false, true] {
            let bytes = Data(repeating: 7, count: 90_000)
            var data = GeneratedZIP.make([.init("one", bytes, deflated: deflated)])
            var policy = limits
            policy.maxTotalBytes = bytes.count
            let zip = try ZipArchive(data: data, limits: policy)
            XCTAssertThrowsError(try zip.contents(of: "one", limit: bytes.count - 1))
            XCTAssertEqual(try zip.contents(of: "one"), bytes)
            let copy = zip
            XCTAssertThrowsError(try copy.contents(of: "one")) { XCTAssertEqual($0 as? OlmLimitError, .total) }
            GeneratedZIP.corruptCRC(&data)
            let corrupt = try ZipArchive(data: data, limits: policy)
            XCTAssertThrowsError(try corrupt.contents(of: "one", verifying: false)) {
                XCTAssertEqual($0 as? ZipArchive.ReadError, .wrongChecksum("one"))
            }
            XCTAssertThrowsError(try corrupt.contents(of: "one")) { XCTAssertEqual($0 as? OlmLimitError, .total) }
            XCTAssertEqual(try ZipArchive(data: data).contents(of: "one"), bytes)
        }
    }

    func testEntryCeilingsAndDeclaredLengths() throws {
        for deflated in [false, true] {
            var data = GeneratedZIP.make([.init("one", Data(count: 12), deflated: deflated)])
            var small = limits
            small.maxEntryBytes = 11
            XCTAssertThrowsError(try ZipArchive(data: data, limits: small).contents(of: "one", limit: .max))
            small = limits
            small.maxCompressedBytes = 11
            XCTAssertThrowsError(try ZipArchive(data: data, limits: small).contents(of: "one"))
            for size: UInt32 in [11, 13] {
                GeneratedZIP.setDeclaredSize(size, in: &data)
                XCTAssertThrowsError(try ZipArchive(data: data).contents(of: "one"))
            }
        }
    }

    func testDeflateFinishesAtTheDeclaredBoundary() throws {
        // Raw DEFLATE generated independently with Python's zlib, wbits = -15.
        let stream = try XCTUnwrap(Data(base64Encoded: "7cMBDQAACAOgcha5799Bg8BGthNVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVXVfw=="))
        let expected = Data(String(repeating: "abcD", count: 32_768).utf8)
        func read(_ raw: Data) throws -> Data {
            let data = GeneratedZIP.make([.init("entry", expected, compressed: raw)])
            return try ZipArchive(data: data, limits: limits).contents(of: "entry")
        }
        XCTAssertEqual(try read(stream), expected)
        XCTAssertThrowsError(try read(Data(stream.dropLast())))
        XCTAssertThrowsError(try read(stream + Data([0])))
    }

    func testDocumentFolderAndAttachmentLimits() throws {
        let xml = Data("<emails n='1'><email><OPFMessageCopyAttachmentList><attachment/></OPFMessageCopyAttachmentList></email></emails>".utf8)
        let data = GeneratedZIP.make([(path, xml)])
        var small = limits
        small.maxFolders = 0
        XCTAssertThrowsError(try OlmFile(data: data, limits: small)) { XCTAssertEqual($0 as? OlmLimitError, .folders) }
        small = limits
        small.maxXMLNodes = 4
        XCTAssertThrowsError(try OlmFile(data: data, limits: small).document(path)) { XCTAssertEqual($0 as? OlmLimitError, .xml) }
        small = limits
        small.maxAttachments = 0
        XCTAssertThrowsError(try OlmFile(data: data, limits: small).document(path)) { XCTAssertEqual($0 as? OlmLimitError, .attachments) }
    }

    func testDeferredAttachmentUsesTheSameChecks() throws {
        let xml = Data("<emails><email><OPFMessageCopyAttachmentList><attachment OPFAttachmentURL='a'/></OPFMessageCopyAttachmentList></email></emails>".utf8)
        var data = GeneratedZIP.make([(path, xml), ("a", Data(count: 12))])
        GeneratedZIP.corruptCRC(&data, entry: 1)
        let file = try OlmFile(data: data, limits: limits)
        let attachment = try XCTUnwrap(try file.item(OlmItemID(path: path, index: 0)).attachments.first)
        XCTAssertThrowsError(try attachment.data()) { XCTAssertEqual($0 as? ZipArchive.ReadError, .wrongChecksum("a")) }
    }
}
