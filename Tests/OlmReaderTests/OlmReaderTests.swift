//
//  OlmReaderTests.swift
//  OlmReaderTests
//

import Inflate
import XCTest
@testable import OlmReader

final class OlmReaderTests: XCTestCase {
    private func sample(_ name: String) throws -> OlmFile {
        // Looks up the folder, not the file: a lookup in a subfolder crashes in Foundation on Linux with Swift 5.9.
        let url = try XCTUnwrap(Bundle.module.url(forResource: "Resources", withExtension: nil)).appendingPathComponent("\(name).olm")
        return try OlmFile(contentsOf: url)
    }

    private func date(_ text: String) throws -> Date {
        return try XCTUnwrap(ISO8601DateFormatter().date(from: text))
    }

    func testFolders() throws {
        let file = try sample("outlook_example")
        XCTAssertEqual(file.accounts.map(\.name), [nil])
        let folders = file.accounts[0].allFolders
        XCTAssertEqual(file.accounts[0].folders.map(\.name).sorted(),
                       ["Address Book", "Calendar", "Deleted Items", "Drafts", "Inbox", "Junk E-mail", "Notes", "Outbox", "Outlook PST", "Sent Items", "Tasks"])
        let counts = Dictionary(uniqueKeysWithValues: folders.map { ($0.path.joined(separator: "/"), file.itemCount(of: $0)) })
        XCTAssertEqual(counts.filter { $0.value > 0 }, ["Address Book": 7, "Calendar": 8, "Tasks": 5, "Notes": 1, "Drafts": 2, "Outlook PST/Drafts": 3,
                                                        "Outlook PST/Inbox": 1, "Outlook PST/Archive": 1])
        XCTAssertEqual(counts["Outlook PST/RSS Feeds/Reuters: Company News"], 0)
        XCTAssertEqual(folders.filter { $0.kind != .mail }.map(\.name).sorted(), ["Address Book", "Calendar", "Notes", "Tasks"])
        for folder in folders {
            XCTAssertEqual(file.items(in: folder).count, file.itemCount(of: folder), folder.name)
        }
        XCTAssertEqual(try file.categories().count, 10)
        XCTAssertEqual(file.check(), [])
        XCTAssertEqual(try sample("bill_rapp").check(), [])
    }

    func testMessages() throws {
        let file = try sample("outlook_example")
        let folders = file.accounts[0].allFolders
        func messages(_ path: [String]) throws -> [OlmMessage] {
            return file.items(in: try XCTUnwrap(folders.first { $0.path == path })).compactMap { if case let .message(message) = $0 { return message } else { return nil } }
        }
        let received = try XCTUnwrap(messages(["Outlook PST", "Inbox"]).first)
        XCTAssertEqual(received.from, [OlmAddress(name: "양정석", address: "dasomoli@gmail.com")])
        XCTAssertEqual(received.to, [OlmAddress(name: "Korean Ubuntu Users Mailing List", address: "ubuntu-ko@lists.ubuntu.com")])
        XCTAssertEqual(received.messageId, "43C49507.8090702@gmail.com")
        XCTAssertEqual(received.sentDate, try date("2006-01-11T05:17:59Z"))
        XCTAssertEqual(received.htmlBody?.hasPrefix("<!DOCTYPE html PUBLIC"), true)
        XCTAssertNil(received.textBody)

        let draft = try XCTUnwrap(messages(["Outlook PST", "Drafts"]).first)
        XCTAssertEqual(draft.subject, "パーティーは何時ですか？")
        XCTAssertEqual(draft.cc, [OlmAddress(name: nil, address: "jane.doe@acme.com")])
        XCTAssertEqual(draft.attachments.map(\.name), ["017091.docx", "037025.docx", "000038.xls"])
        XCTAssertEqual(draft.attachments.map(\.statedSize), [50614, 128_655, 96904])
        XCTAssertEqual(draft.attachments.map(\.size), [37440, 95167, 71680])
        XCTAssertEqual(try draft.attachments.map { try $0.data().count }, [37440, 95167, 71680])
        XCTAssertEqual(try draft.attachments[0].data().prefix(2), Data("PK".utf8))

        let all = folders.flatMap { file.items(in: $0) }.compactMap { if case let .message(message) = $0 { return message } else { return nil } }
        XCTAssertEqual(all.filter { $0.flagStatus == .flagged }.map(\.dueDate), [try date("2018-06-29T06:00:00Z")])
        XCTAssertEqual(all.flatMap(\.categories), [OlmCategory(name: "Blue Category", color: OlmCategory.Color(red: 0.61, green: 0.61, blue: 0.61))])
    }

    func testImportedMail() throws {
        let file = try sample("bill_rapp")
        let inbox = try XCTUnwrap(file.accounts[0].allFolders.first { $0.path.suffix(3) == ["Rapp, Bill (Non-Privileged)", "Rapp, Bill", "Inbox"] })
        guard case let .message(message) = try file.item(OlmItemID(path: inbox.documentPaths[7], index: 0)) else {
            return XCTFail("Not a message")
        }
        XCTAssertEqual(message.subject, "PSA and Confirm Form")
        // The archive has "Deborah Culver" <Deborah Culver/HOU/EES@EES> as the name.
        XCTAssertEqual(message.from, [OlmAddress(name: "Deborah Culver", address: "Deborah Culver/HOU/EES@EES")])
        XCTAssertEqual(message.to.map(\.name), ["EESO Legal", "Barbara Hankins"])
        XCTAssertNil(message.htmlBody, "A plain text body is in the HTML element too.")
        XCTAssertEqual(message.textBody?.hasPrefix("For those of you beginning"), true)
        XCTAssertEqual(message.priority, 4)
        XCTAssertTrue(message.isRead)
        XCTAssertEqual(try message.attachments[0].data().prefix(4), Data([0xD0, 0xCF, 0x11, 0xE0]))
    }

    func testCalendar() throws {
        let file = try sample("outlook_example")
        let calendar = try XCTUnwrap(file.accounts[0].folders.first { $0.kind == .calendar })
        let events = file.items(in: calendar).compactMap { if case let .appointment(event) = $0 { return event } else { return nil } }
        let first = try XCTUnwrap(events.first { $0.summary == "This is a calendar entry" })
        XCTAssertEqual(first.startDate, try date("2018-06-18T16:30:00Z"))
        XCTAssertEqual(first.endDate, try date("2018-06-18T17:00:00Z"))
        XCTAssertEqual(first.reminderInterval, 900)
        XCTAssertNil(first.recurrence)
        let weekly = try XCTUnwrap(events.first { $0.summary == "Weekly Recurring meeting" })
        XCTAssertEqual(weekly.recurrence?.type, "Weekly")
        XCTAssertEqual(weekly.recurrence?.weekdays, [.monday])
        XCTAssertEqual(weekly.recurrence?.occurrenceCount, 27)
        XCTAssertEqual(weekly.recurrence?.endDate, try date("2018-12-18T07:00:00Z"))
        XCTAssertEqual(events.first { $0.summary == "All day meeting" }?.isAllDay, true)
        XCTAssertEqual(events.compactMap(\.location).sorted(), ["Over there", "your place, then mine"])
        XCTAssertEqual(weekly.startTimeZoneData?.hasPrefix("BEGIN:VCALENDAR\n"), true)
    }

    /// Neither sample has a deleted or changed occurrence, so this archive is made from the elements in the format's schema.
    func testOccurrences() throws {
        let calendar = """
            <?xml version="1.0" encoding="UTF-8"?><appointments>\
            <appointment><OPFCalendarEventCopySummary>Series</OPFCalendarEventCopySummary><OPFCalendarEventCopyNegativeExceptions>\
            <XMLElementDate>2018-06-25T17:30:00</XMLElementDate><XMLElementDate>2018-07-09T17:30:00</XMLElementDate></OPFCalendarEventCopyNegativeExceptions></appointment>\
            <appointment><OPFCalendarEventCopySummary>Moved</OPFCalendarEventCopySummary>\
            <OPFCalendarEventCopyRecurrenceId>2018-07-02T17:30:00</OPFCalendarEventCopyRecurrenceId></appointment></appointments>
            """
        let file = try OlmFile(data: archive([("Local/Calendar/Calendar.xml", calendar)]))
        let folder = try XCTUnwrap(file.accounts.flatMap(\.folders).first { $0.kind == .calendar })
        let events = file.items(in: folder).compactMap { if case let .appointment(event) = $0 { return event } else { return nil } }
        XCTAssertEqual(events.map(\.deletedOccurrences), [[try date("2018-06-25T17:30:00Z"), try date("2018-07-09T17:30:00Z")], []])
        XCTAssertEqual(events.map(\.originalStartDate), [nil, try date("2018-07-02T17:30:00Z")])
    }

    func testContactsTasksAndNotes() throws {
        let file = try sample("outlook_example")
        let items = file.accounts[0].folders.filter { $0.kind != .mail }.flatMap { file.items(in: $0) }
        let contact = try XCTUnwrap(items.compactMap { if case let .contact(contact) = $0, contact.nickname == "Homey" { return contact } else { return nil } }.first)
        XCTAssertEqual(contact.phone(.mobile), "123-123-1234")
        XCTAssertEqual(contact.postalAddress(.home)?.street?.hasPrefix("742 Evergreen Terrace"), true)
        XCTAssertEqual(contact.company, "Burns Nuclear Plant")
        XCTAssertEqual(contact.emailAddresses.count, Set(contact.emailAddresses).count)
        XCTAssertFalse(contact.emailAddresses.isEmpty)
        XCTAssertEqual(contact.birthday, try date("2018-06-20T06:00:00Z"))

        let groups = items.compactMap { if case let .group(group) = $0 { return group } else { return nil } }
        XCTAssertEqual(groups.map(\.displayName), ["list 1", "list2  - with category & followup"])
        XCTAssertEqual(groups.flatMap(\.members).count, 3)

        let tasks = items.compactMap { if case let .task(task) = $0 { return task } else { return nil } }
        XCTAssertEqual(tasks.count, 5)
        XCTAssertEqual(tasks.filter { $0.completedDate != nil }.count, 1)
        XCTAssertEqual(tasks.compactMap(\.textBody).map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.sorted(), ["This is a task", "This is the task"])
        let notes = items.compactMap { if case let .note(note) = $0 { return note } else { return nil } }
        XCTAssertEqual(notes.map(\.title), ["note 1"])
        XCTAssertEqual(notes.first?.htmlBody?.hasPrefix("<html"), true)
    }

    // MARK: Archives

    /// A ZIP archive of stored files.
    private func archive(_ files: [(String, String)], zip64: Bool = false, flags: UInt16 = 0) -> Data {
        var data = Data(), directory = Data()
        func append<T: FixedWidthInteger>(_ value: T, to data: inout Data) { withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) } }
        for (path, text) in files {
            let offset = data.count, contents = Data(text.utf8), crc = Inflate.crc32(contents)
            append(UInt32(0x0403_4B50), to: &data)
            for value in [45, flags, 0, 0, 0] as [UInt16] { append(value, to: &data) }
            for value in [crc, UInt32(contents.count), UInt32(contents.count)] { append(value, to: &data) }
            append(UInt16(path.utf8.count), to: &data); append(UInt16(0), to: &data)
            data.append(contentsOf: path.utf8); data.append(contents)

            append(UInt32(0x0201_4B50), to: &directory)
            for value in [45, 45, flags, 0, 0, 0] as [UInt16] { append(value, to: &directory) }
            append(crc, to: &directory)
            for _ in 0..<2 { append(zip64 ? UInt32.max : UInt32(contents.count), to: &directory) }
            for value in [UInt16(path.utf8.count), zip64 ? 28 : 0, 0, 0, 0] as [UInt16] { append(value, to: &directory) }
            append(UInt32(0), to: &directory); append(zip64 ? UInt32.max : UInt32(offset), to: &directory)
            directory.append(contentsOf: path.utf8)
            if zip64 {
                append(UInt16(1), to: &directory); append(UInt16(24), to: &directory)
                for value in [contents.count, contents.count, offset] { append(UInt64(value), to: &directory) }
            }
        }
        let start = data.count
        data.append(directory)
        if zip64 {
            let record = data.count
            append(UInt32(0x0606_4B50), to: &data); append(UInt64(44), to: &data)
            append(UInt16(45), to: &data); append(UInt16(45), to: &data); append(UInt32(0), to: &data); append(UInt32(0), to: &data)
            for value in [files.count, files.count, directory.count, start] { append(UInt64(value), to: &data) }
            append(UInt32(0x0706_4B50), to: &data); append(UInt32(0), to: &data); append(UInt64(record), to: &data); append(UInt32(1), to: &data)
        }
        append(UInt32(0x0605_4B50), to: &data); append(UInt32(0), to: &data)
        for _ in 0..<2 { append(zip64 ? UInt16.max : UInt16(files.count), to: &data) }
        append(zip64 ? UInt32.max : UInt32(directory.count), to: &data); append(zip64 ? UInt32.max : UInt32(start), to: &data); append(UInt16(0), to: &data)
        return data
    }

    private let inbox = "Accounts/anna@example.com/com.microsoft.__Messages/Inbox/message_00000.xml"

    func testArchives() throws {
        let deflated = try OlmFile(data: XCTUnwrap(Data(base64Encoded: "UEsDBBQAAAAIAENfll22FIx8YwAAAHkEAAA2AAAATG9jYWwvY29tLm1pY3Jvc29mdC5fX01lc3NhZ2VzL0luYm94L21lc3NhZ2VfMDAwMDAueG1ss0nNTczMKVZIzUnNTc0rcc4vzSuxVTJUsrMBS9jZ+Ae4+aYWFyempzrnF1QGlyZlpSaX2LmkpuUklqSm2Ohjl0fT5pSfUmlXklpRojBKjBKjxLAm0MsEcOa30YeWJxC62A4AUEsBAhQDFAAAAAgAQ1+WXbYUjHxjAAAAeQQAADYAAAAAAAAAAAAAAIABAAAAAExvY2FsL2NvbS5taWNyb3NvZnQuX19NZXNzYWdlcy9JbmJveC9tZXNzYWdlXzAwMDAwLnhtbFBLBQYAAAAAAQABAGQAAAC3AAAAAAA=")))
        let message = try deflated.item(OlmItemID(path: "Local/com.microsoft.__Messages/Inbox/message_00000.xml", index: 0))
        XCTAssertEqual(message.title, "Deflated")
        XCTAssertEqual(message.element.child("OPFMessageCopyBody")?.text.count, 1000)
        XCTAssertEqual(deflated.check(), [])

        for zip64 in [false, true] {
            // A slice, whose indices don't start at 0.
            let data = Data([1, 2, 3]) + archive([(inbox, "<emails><email><OPFMessageCopySubject>A</OPFMessageCopySubject></email></emails>")], zip64: zip64)
            let file = try OlmFile(data: data.dropFirst(3))
            XCTAssertEqual(file.accounts.map(\.name), ["anna@example.com"])
            XCTAssertEqual(file.accounts[0].folders.map(\.name), ["Inbox"])
            XCTAssertEqual(file.items(in: file.accounts[0].folders[0]).map(\.title), ["A"])
        }

        XCTAssertThrowsError(try OlmFile(data: Data("not a ZIP archive, but long enough".utf8))) { XCTAssertEqual($0 as? OlmFile.ReadError, .notAnArchive) }
        XCTAssertThrowsError(try OlmFile(data: archive([("word/document.xml", "<a/>")]))) { XCTAssertEqual($0 as? OlmFile.ReadError, .notAnOlmFile) }
    }

    func testProblems() throws {
        let attachment = #"<OPFMessageCopyAttachmentList><messageAttachment OPFAttachmentURL="Local/gone"/></OPFMessageCopyAttachmentList>"#
        var data = archive([(inbox, "<emails elementCount=\"2\"><email>\(attachment)</email></emails>"), (inbox + "2.xml", "<emails><email><OPFMessageCopySubject>Cut"), (inbox + "3.xml", "text")])
        XCTAssertEqual(try OlmFile(data: data).check().map(\.kind), [.wrongItemCount(stated: 2, found: 1), .missingAttachment(path: "Local/gone"), .cutShort, .notXML])
        let range = try XCTUnwrap(data.range(of: Data("elementCount".utf8)))
        data[range.lowerBound] = UInt8(ascii: "E")
        let damaged = try OlmFile(data: data)
        XCTAssertEqual(damaged.check().first?.kind, .unreadable(.wrongChecksum(inbox)))
        XCTAssertEqual(damaged.items(in: damaged.accounts[0].folders[0]).map(\.title), [nil, "Cut"], "What can be read of a damaged file is.")

        let encrypted = try OlmFile(data: archive([(inbox, "x")], flags: 1))
        XCTAssertEqual(encrypted.check().map(\.kind), [.unreadable(.encrypted(inbox))])
        XCTAssertThrowsError(try encrypted.item(OlmItemID(path: "none", index: 0)))
    }

    /// Damaged archives are read or refused, and never crash.
    func testDamagedArchives() throws {
        let data = archive([(inbox, "<emails elementCount=\"1\"><email a='b'><OPFMessageCopySubject>A &amp; B</OPFMessageCopySubject></email></emails>")], zip64: true)
        var random = SystemRandomNumberGenerator()
        for length in 0..<data.count {
            _ = try? OlmFile(data: data.prefix(length)).check()
        }
        for _ in 0..<3000 {
            var changed = data
            for _ in 0..<Int.random(in: 1...4, using: &random) {
                changed[Int.random(in: 0..<changed.count, using: &random)] = UInt8.random(in: 0...255, using: &random)
            }
            _ = try? OlmFile(data: changed).check()
        }
    }

    // MARK: Comparing

    func testDifferences() throws {
        let inbox = "Local/com.microsoft.__Messages/Inbox/message_0000", archived = "Local/com.microsoft.__Messages/Archive/message_0000"
        func message(_ id: String?, _ subject: String, _ more: String = "") -> String {
            let id = id.map { "<OPFMessageCopyMessageID>\($0)</OPFMessageCopyMessageID>" } ?? ""
            return "<emails><email>\(id)<OPFMessageCopySubject>\(subject)</OPFMessageCopySubject>\(more)</email></emails>"
        }
        func attached(_ path: String) -> String {
            return "<OPFMessageCopyAttachmentList><messageAttachment OPFAttachmentName=\"a.txt\" OPFAttachmentURL=\"\(path)\"/></OPFMessageCopyAttachmentList>"
        }
        let read = "<OPFMessageGetIsRead>1E0</OPFMessageGetIsRead>", unread = "<OPFMessageGetIsRead>0E0</OPFMessageGetIsRead>"
        let contacts = "Local/Address Book/Contacts.xml"
        func contact(_ name: String, _ phone: String) -> String {
            return "<contact><OPFContactCopyDisplayName>\(name)</OPFContactCopyDisplayName><OPFContactCopyHomePhone>\(phone)</OPFContactCopyHomePhone></contact>"
        }
        let older = try OlmFile(data: archive([
            (inbox + "0.xml", message("<1>", "Same")),
            (inbox + "1.xml", message("<2>", "Read later", unread)),
            (inbox + "2.xml", message("<3>", "Removed")),
            (inbox + "3.xml", message("<4>", "Moved")),
            (inbox + "4.xml", message("<5>", "Same file", attached("Local/com.microsoft.__Attachments/1"))),
            (inbox + "5.xml", message("<6>", "Other file", attached("Local/com.microsoft.__Attachments/2"))),
            (inbox + "6.xml", message("<7>", "Twice")),
            (inbox + "7.xml", message(nil, "Draft", unread)),
            ("Local/com.microsoft.__Attachments/1", "one"), ("Local/com.microsoft.__Attachments/2", "two"),
            (contacts, "<contacts>\(contact("Anna", "1"))\(contact("Ben", "2"))</contacts>"),
        ]))
        // The messages have other paths, as they do after one above them is deleted.
        let newer = try OlmFile(data: archive([
            (inbox + "0.xml", message("<8>", "Added")),
            (inbox + "1.xml", message("<1>", "Same")),
            (inbox + "2.xml", message("<2>", "Read later", read)),
            (inbox + "3.xml", message("<5>", "Same file", attached("Local/com.microsoft.__Attachments/9"))),
            (inbox + "4.xml", message("<6>", "Other file", attached("Local/com.microsoft.__Attachments/8"))),
            (inbox + "5.xml", message("<7>", "Twice")),
            (inbox + "6.xml", message("<7>", "Twice")),
            (inbox + "7.xml", message(nil, "Draft", read)),
            (archived + "0.xml", message("<4>", "Moved")),
            ("Local/com.microsoft.__Attachments/9", "one"), ("Local/com.microsoft.__Attachments/8", "six"),
            (contacts, "<contacts>\(contact("Ben", "3"))\(contact("Anna", "1"))</contacts>"),
        ]))

        let difference = newer.difference(from: older)
        XCTAssertEqual(difference.added.map(\.title), ["Added", "Twice"])
        XCTAssertEqual(difference.removed.map(\.title), ["Removed"])
        XCTAssertEqual(difference.unchangedCount, 4)
        XCTAssertEqual(difference.addedFolders.map(\.path), [["Archive"]])
        XCTAssertEqual(difference.removedFolders, [])
        let changes = Dictionary(uniqueKeysWithValues: difference.changed.map { ($0.newer.title ?? "", $0) })
        XCTAssertEqual(changes.mapValues(\.fields), ["Read later": ["OPFMessageGetIsRead"], "Moved": [], "Other file": ["OPFMessageCopyAttachmentList"],
                                                     "Draft": ["OPFMessageGetIsRead"], "Ben": ["OPFContactCopyHomePhone"]])
        XCTAssertEqual(changes.filter { $0.value.isMoved }.map(\.key), ["Moved"])
        XCTAssertEqual(changes["Moved"]?.older.folder, ["Inbox"])
        XCTAssertEqual(changes["Ben"]?.older.id, OlmItemID(path: contacts, index: 1))

        let reversed = older.difference(from: newer)
        XCTAssertEqual(reversed.added, difference.removed)
        XCTAssertEqual(Set(reversed.removed), Set(difference.added))
        XCTAssertEqual(reversed.removedFolders, difference.addedFolders)
    }

    func testSamplesAreTheSameAsThemselves() throws {
        for name in ["outlook_example", "bill_rapp"] {
            let file = try sample(name)
            let difference = file.difference(from: try sample(name))
            XCTAssertTrue(difference.isEmpty, name)
            XCTAssertEqual(difference.unchangedCount, file.accounts.flatMap(\.allFolders).reduce(0) { $0 + file.itemCount(of: $1) })
        }
        let difference = try sample("bill_rapp").difference(from: sample("outlook_example"))
        XCTAssertEqual(difference.unchangedCount, 1, "Both archives have the contact named tom, with the same fields.")
    }

    // MARK: XML

    func testXML() throws {
        let element = try XCTUnwrap(OlmElement(document: Data("<?xml version=\"1.0\"?>\n<a x='1'><b>1</b> <c/><d>2<e>3</d></a>\n".utf8)))
        func xml(_ element: OlmElement?) -> String? {
            return element.map { String(decoding: $0.xml, as: UTF8.self) }
        }
        XCTAssertEqual(xml(element), "<a x='1'><b>1</b> <c/><d>2<e>3</d></a>")
        XCTAssertEqual(element.children.map(xml), ["<b>1</b>", "<c/>", "<d>2<e>3</d>"])
        XCTAssertEqual(xml(element.child("d")?.children.first), "<e>3", "The element has no end tag.")
        XCTAssertEqual(xml(OlmElement(document: Data("<a><b>cut".utf8))), "<a><b>cut")
    }

    func testElements() throws {
        func text(_ xml: String) -> String? {
            return OlmElement(document: Data(xml.utf8))?.text
        }
        XCTAssertEqual(text("<a>x &amp; y &#x41;&#66; &lt;&gt;&quot;&apos;</a>"), "x & y AB <>\"'")
        XCTAssertEqual(text("<a>&unknown; & &#xD800; &#;</a>"), "&unknown; & \u{FFFD} &#;")
        XCTAssertEqual(text("<?xml version=\"1.0\"?><!-- <b> --><a>one\r\ntwo\rthree<![CDATA[ <b> & ]]><!-- no -->four</a>"), "one\ntwo\nthree <b> & four")
        XCTAssertEqual(text("<a>\u{1}\u{B}</a>"), "\u{1}\u{B}", "Characters XML doesn't allow are kept.")
        XCTAssertNil(text("no element"))

        let element = try XCTUnwrap(OlmElement(document: Data("<a b=\"1 &amp; 2\" c='/' d = \"x>y\"><e/><f><g>1E0</g></f></h><e>2</e></a>".utf8)))
        XCTAssertEqual(element.attributes, ["b": "1 & 2", "c": "/", "d": "x>y"])
        XCTAssertEqual(element.attribute("c"), "/")
        XCTAssertEqual(element.children.map(\.name), ["e", "f", "e"])
        XCTAssertEqual(element.child("f")?.child("g")?.number, 1)
        XCTAssertTrue(element.isComplete)
        let unclosed = try XCTUnwrap(OlmElement(document: Data("<a><b><c>1</b><d>2</d></a>".utf8)))
        XCTAssertEqual(unclosed.children.map(\.name), ["b", "d"])
        XCTAssertEqual(unclosed.child("b")?.child("c")?.text, "1")
        // Deep nesting is flattened rather than overflowing the stack.
        XCTAssertNotNil(OlmElement(document: Data(String(repeating: "<a>", count: 100_000).utf8)))
    }

    func testDates() throws {
        XCTAssertEqual(OlmDate.parse("2018-06-21T01:46:16"), try date("2018-06-21T01:46:16Z"))
        XCTAssertEqual(OlmDate.parse(" 2000-02-29T23:59:59.500Z "), try date("2000-02-29T23:59:59Z"))
        XCTAssertEqual(OlmDate.parse("1969-12-31T00:00:00"), try date("1969-12-31T00:00:00Z"))
        for text in ["", "2018-06-21", "2018-13-21T01:46:16", "20x8-06-21T01:46:16"] {
            XCTAssertNil(OlmDate.parse(text))
        }
    }
}
