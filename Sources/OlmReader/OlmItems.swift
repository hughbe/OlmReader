//
//  OlmItems.swift
//  OlmReader
//

import Foundation

/// An item in an .olm archive.
public enum OlmItem: Sendable {
    case message(OlmMessage)
    case appointment(OlmAppointment)
    case contact(OlmContact)
    case group(OlmGroup)
    case task(OlmTask)
    case note(OlmNote)

    /// Reads an item from its element, or gives nil if the element isn't an item. The archive is where its attachments are.
    public init?(_ element: OlmElement, archive: ZipArchive) {
        switch element.name {
        case "email": self = .message(OlmMessage(element: element, archive: archive))
        case "appointment": self = .appointment(OlmAppointment(element: element, archive: archive))
        case "contact": self = .contact(OlmContact(element: element))
        case "group": self = .group(OlmGroup(element: element))
        case "task": self = .task(OlmTask(element: element))
        case "note": self = .note(OlmNote(element: element))
        default: return nil
        }
    }

    /// The item's XML element.
    public var element: OlmElement {
        switch self {
        case let .message(item): return item.element
        case let .appointment(item): return item.element
        case let .contact(item): return item.element
        case let .group(item): return item.element
        case let .task(item): return item.element
        case let .note(item): return item.element
        }
    }

    /// The subject, summary, name or title.
    public var title: String? {
        switch self {
        case let .message(item): return item.subject
        case let .appointment(item): return item.summary
        case let .contact(item): return item.displayName
        case let .group(item): return item.displayName
        case let .task(item): return item.name
        case let .note(item): return item.title
        }
    }

    public var attachments: [OlmAttachment] {
        switch self {
        case let .message(item): return item.attachments
        case let .appointment(item): return item.attachments
        default: return []
        }
    }
}

// MARK: - Values

extension OlmElement {
    /// The text of a child, or nil if there's no such child or it's empty.
    func string(_ name: String) -> String? {
        return child(name).map(\.text).flatMap { $0.isEmpty ? nil : $0 }
    }

    func date(_ name: String) -> Date? {
        return child(name)?.date
    }

    func integer(_ name: String) -> Int? {
        return child(name)?.number.flatMap { Int(exactly: $0.rounded()) }
    }

    /// A child that's 0 or 1. Outlook writes -1 for a value that isn't set.
    func flag(_ name: String) -> Bool? {
        return child(name)?.number.flatMap { $0 < 0 ? nil : $0 != 0 }
    }

    func addresses(_ name: String) -> [OlmAddress] {
        return child(name)?.children.compactMap(OlmAddress.init) ?? []
    }

    func categories(_ list: String) -> [OlmCategory] {
        return child(list)?.children.compactMap(OlmCategory.init(attributesOf:)) ?? []
    }

    func attachments(_ name: String, archive: ZipArchive) -> [OlmAttachment] {
        return child(name)?.children.map { OlmAttachment(element: $0, archive: archive) } ?? []
    }
}

/// A name and an email address.
public struct OlmAddress: Sendable, Hashable {
    /// The name, or nil if the archive has none, or has the address in its place.
    public let name: String?
    /// The address, or nil if there's none. It can be one that isn't an internet address, such as a Lotus Notes one.
    public let address: String?

    public init(name: String?, address: String?) {
        self.name = name
        self.address = address
    }

    init?(_ element: OlmElement) {
        let address = element.attribute("OPFContactEmailAddressAddress")?.trimmingCharacters(in: .whitespaces) ?? ""
        var name = element.attribute("OPFContactEmailAddressName")?.trimmingCharacters(in: .whitespaces) ?? ""
        // In mail imported from a .pst file, the name can be the whole mailbox: "Anna Smith" <anna@example.com>.
        if !address.isEmpty, name.hasSuffix("<\(address)>") {
            name = String(name.dropLast(address.count + 2)).trimmingCharacters(in: .whitespaces)
        }
        if name.count >= 2, name.hasPrefix("\""), name.hasSuffix("\"") {
            name = String(name.dropFirst().dropLast()).replacingOccurrences(of: "\\\"", with: "\"")
        }
        guard !name.isEmpty || !address.isEmpty else {
            return nil
        }
        self.init(name: name.isEmpty || name == address ? nil : name, address: address.isEmpty ? nil : address)
    }
}

/// A category, with its colour.
public struct OlmCategory: Sendable, Hashable {
    public struct Color: Sendable, Hashable {
        /// From 0 to 1.
        public let red, green, blue: Double

        public init(red: Double, green: Double, blue: Double) {
            self.red = red
            self.green = green
            self.blue = blue
        }
    }

    public let name: String
    public let color: Color?

    public init(name: String, color: Color?) {
        self.name = name
        self.color = color
    }

    init?(attributesOf element: OlmElement) {
        guard let name = element.attribute("OPFCategoryCopyName"), !name.isEmpty else {
            return nil
        }
        self.name = name
        // "r:0.40 g:0.27 b:0.80"
        var parts: [Substring: Double] = [:]
        for part in element.attribute("OPFCategoryCopyBackgroundColor")?.split(separator: " ") ?? [] {
            let pair = part.split(separator: ":")
            if pair.count == 2 {
                parts[pair[0]] = Double(pair[1])
            }
        }
        if let red = parts["r"], let green = parts["g"], let blue = parts["b"] {
            color = Color(red: red, green: green, blue: blue)
        } else {
            color = nil
        }
    }
}

/// A file attached to a message or an appointment.
public struct OlmAttachment: Sendable {
    public let element: OlmElement
    private let archive: ZipArchive

    init(element: OlmElement, archive: ZipArchive) {
        self.element = element
        self.archive = archive
    }

    private func value(_ name: String) -> String? {
        return element.attribute(name).flatMap { $0.isEmpty ? nil : $0 }
    }

    public var name: String? {
        return value("OPFAttachmentName")
    }

    /// The media type, such as "image/png".
    public var contentType: String? {
        return value("OPFAttachmentContentType")
    }

    /// The ID that "cid:" URLs in the HTML body refer to it by.
    public var contentId: String? {
        return value("OPFAttachmentContentID")
    }

    /// The file's path in the archive.
    public var path: String? {
        return value("OPFAttachmentURL")
    }

    /// The file in the archive, or nil if it isn't there.
    public var entry: ZipArchive.Entry? {
        return path.flatMap { archive[$0] }
    }

    /// The file's size in bytes, or nil if it isn't in the archive.
    public var size: Int? {
        return entry?.size
    }

    /// The size Outlook wrote, rounded to six digits. It's about a third larger than the file, as if the file were in base64.
    public var statedSize: Int? {
        return value("OPFAttachmentContentFileSize").flatMap { Double($0) }.flatMap { Int(exactly: $0.rounded()) }
    }

    /// The file's contents.
    public func data() throws -> Data {
        guard let path else {
            throw ZipArchive.ReadError.missing(name ?? "")
        }
        return try archive.contents(of: path)
    }
}

/// Whether an item is marked for following up.
public enum OlmFlagStatus: Int, Sendable, Hashable {
    case none = 0
    case flagged = 1
    case completed = 2
}

/// Text that Outlook keeps in two forms.
private func isHTML(_ text: String) -> Bool {
    guard let start = text.first(where: { !$0.isWhitespace }), start == "<" else {
        return false
    }
    return text.prefix(2000).range(of: "<(!doctype|html|head|meta|body|div|p|br|span|font|table)\\b", options: [.regularExpression, .caseInsensitive]) != nil
}

// MARK: - Messages

/// A mail message.
public struct OlmMessage: Sendable {
    public let element: OlmElement
    private let archive: ZipArchive

    init(element: OlmElement, archive: ZipArchive) {
        self.element = element
        self.archive = archive
    }

    public var subject: String? { element.string("OPFMessageCopySubject") }
    public var from: [OlmAddress] { element.addresses("OPFMessageCopyFromAddresses") }
    /// Who sent the message, where the archive says that separately from who it's from.
    public var sender: OlmAddress? { element.addresses("OPFMessageCopySenderAddress").first }
    public var to: [OlmAddress] { element.addresses("OPFMessageCopyToAddresses") }
    public var cc: [OlmAddress] { element.addresses("OPFMessageCopyCCAddresses") }
    public var bcc: [OlmAddress] { element.addresses("OPFMessageCopyBCCAddresses") }
    public var replyTo: [OlmAddress] { element.addresses("OPFMessageCopyReplyToAddresses") }

    public var sentDate: Date? { element.date("OPFMessageCopySentTime") }
    public var receivedDate: Date? { element.date("OPFMessageCopyReceivedTime") }
    public var modificationDate: Date? { element.date("OPFMessageCopyModDate") }

    /// The Message-ID, without angle brackets.
    public var messageId: String? { element.string("OPFMessageCopyMessageID") }
    public var inReplyTo: String? { element.string("OPFMessageCopyInReplyTo") }
    public var references: String? { element.string("OPFMessageCopyReferences") }
    public var threadTopic: String? { element.string("OPFMessageCopyThreadTopic") }
    /// The Thread-Index header field: PidTagConversationIndex, in base64.
    public var threadIndex: String? { element.string("OPFMessageCopyThreadIndex") }
    /// The message's source, or its header, in the archives that have it.
    public var source: String? { element.string("OPFMessageCopySource") }
    /// The calendar data of a meeting request or response.
    public var meetingData: String? { element.string("OPFMessageCopyMeetingData") }

    /// The HTML body, or nil if the message is plain text. Outlook writes a plain text body into the HTML element too.
    public var htmlBody: String? {
        guard let html = element.string("OPFMessageCopyHTMLBody") else {
            return nil
        }
        return element.flag("OPFMessageGetHasHTML") ?? isHTML(html) ? html : nil
    }

    /// The plain text body, or nil if the archive has only HTML.
    public var textBody: String? {
        guard let text = element.string("OPFMessageCopyBody") else {
            return htmlBody == nil ? element.string("OPFMessageCopyHTMLBody") : nil
        }
        return htmlBody != nil && isHTML(text) ? nil : text
    }

    public var attachments: [OlmAttachment] { element.attachments("OPFMessageCopyAttachmentList", archive: archive) }
    public var categories: [OlmCategory] { element.categories("OPFMessageCopyCategoryList") }

    public var isRead: Bool { element.flag("OPFMessageGetIsRead") ?? true }
    /// Whether the message was sent from this account, or is a draft.
    public var isOutgoing: Bool { element.flag("OPFMessageIsOutgoing") ?? false }
    public var wasSent: Bool? { element.flag("OPFMessageGetWasSent") }
    /// Whether it's a meeting request or response.
    public var isCalendarMessage: Bool { element.flag("OPFMessageIsCalendarMessage") ?? false }
    /// The priority from 1, the highest, to 5. 3 is normal.
    public var priority: Int? { element.integer("OPFMessageGetPriority") }

    public var flagStatus: OlmFlagStatus { element.integer("OPFMessageCopyGetFlagStatus").flatMap(OlmFlagStatus.init) ?? .none }
    public var startDate: Date? { element.date("OPFMessageCopyStartDateTime") }
    public var dueDate: Date? { element.date("OPFMessageCopyDueDateTime") }
    public var completedDate: Date? { element.date("OPFMessageCopyCompletedDateTime") }
    public var reminderDate: Date? { element.date("OPFMessageCopyReminderDateTime") }
}

// MARK: - Calendar

/// An appointment or a meeting.
public struct OlmAppointment: Sendable {
    /// The values of [MS-OXOCAL] 2.2.1.2.
    public enum BusyStatus: Int, Sendable, Hashable {
        case free = 0
        case tentative = 1
        case busy = 2
        case outOfOffice = 3
        case workingElsewhere = 4
    }

    public struct Attendee: Sendable, Hashable {
        public let name: String?
        public let address: String?
        /// The attendee's response, as Outlook wrote it.
        public let status: Int?
        /// Whether the attendee is required, optional or a resource, as Outlook wrote it.
        public let type: Int?
    }

    public let element: OlmElement
    private let archive: ZipArchive

    init(element: OlmElement, archive: ZipArchive) {
        self.element = element
        self.archive = archive
    }

    public var summary: String? { element.string("OPFCalendarEventCopySummary") }
    public var location: String? { element.string("OPFCalendarEventCopyLocation") }
    /// The start. An all-day event starts at midnight in `startTimeZone`.
    public var startDate: Date? { element.date("OPFCalendarEventCopyStartTime") }
    public var endDate: Date? { element.date("OPFCalendarEventCopyEndTime") }
    /// The time zone's name, such as "(UTC-07:00) Mountain Time (US & Canada)".
    public var startTimeZone: String? { element.string("OPFCalendarEventCopyStartTimeZone") }
    public var endTimeZone: String? { element.string("OPFCalendarEventCopyEndTimeZone") }
    /// The start's time zone as an iCalendar VTIMEZONE.
    public var startTimeZoneData: String? { element.string("OPFCalendarEventGetStartTimeZoneICSData") }
    public var isAllDay: Bool { element.flag("OPFCalendarEventGetIsAllDayEvent") ?? false }
    public var isPrivate: Bool { element.flag("OPFCalendarEventGetIsPrivate") ?? false }
    public var busyStatus: BusyStatus? { element.integer("OPFCalendarEventCopyFreeBusyStatus").flatMap(BusyStatus.init) }
    public var uuid: String? { element.string("OPFCalendarEventCopyUUID") }
    public var modificationDate: Date? { element.date("OPFCalendarEventCopyModDate") }
    public var organizer: String? { element.string("OPFCalendarEventCopyOrganizer") }

    public var attendees: [Attendee] {
        return element.child("OPFCalendarEventCopyAttendeeList")?.children.map { attendee in
            func value(_ name: String) -> String? {
                return attendee.attribute("OPFCalendarAttendee" + name).flatMap { $0.isEmpty ? nil : $0 }
            }
            func integer(_ name: String) -> Int? {
                return value(name).flatMap { Double($0) }.flatMap { Int(exactly: $0) }
            }
            return Attendee(name: value("Name"), address: value("Address"), status: integer("Status"), type: integer("Type"))
        } ?? []
    }

    public var htmlBody: String? { element.string("OPFCalendarEventCopyDescription").flatMap { isHTML($0) ? $0 : nil } }
    public var textBody: String? {
        return element.string("OPFCalendarEventCopyDescriptionPlain") ?? element.string("OPFCalendarEventCopyDescription").flatMap { isHTML($0) ? nil : $0 }
    }

    public var hasReminder: Bool { element.flag("OPFCalendarEventGetHasReminder") ?? false }
    /// How long before the start the reminder is, in seconds.
    public var reminderInterval: TimeInterval? { element.child("OPFCalendarEventCopyReminderDelta")?.number }
    public var isRecurring: Bool { element.flag("OPFCalendarEventIsRecurring") ?? false }
    public var recurrence: OlmRecurrence? { element.child("OPFCalendarEventCopyRecurrence").map(OlmRecurrence.init) }
    /// The occurrences of a repeating appointment that were deleted, by when each would have started.
    public var deletedOccurrences: [Date] { element.child("OPFCalendarEventCopyNegativeExceptions")?.children.compactMap(\.date) ?? [] }
    /// For one changed occurrence of a repeating appointment, when it would have started without the change.
    public var originalStartDate: Date? { element.date("OPFCalendarEventCopyRecurrenceId") }
    public var attachments: [OlmAttachment] { element.attachments("OPFCalendarEventCopyAttachmentList", archive: archive) }
    public var categories: [OlmCategory] { element.categories("OPFCalendarEventCopyCategoryList") }
}

/// How an appointment or a task repeats.
public struct OlmRecurrence: Sendable {
    public enum Weekday: String, Sendable, Hashable, CaseIterable {
        case sunday, monday, tuesday, wednesday, thursday, friday, saturday
    }

    public let element: OlmElement

    private var pattern: OlmElement? { element.child("OPFRecurrencePattern") }

    /// The kind of pattern as Outlook wrote it, without the start that every one has: "Daily", "Weekly" or "AbsoluteMonthly", for example.
    public var type: String? {
        let prefix = "OPFRecurrencePattern"
        return pattern?.string("OPFRecurrencePatternType").map { $0.hasPrefix(prefix) ? String($0.dropFirst(prefix.count)) : $0 }
    }

    /// 2 for every second day, week, month or year.
    public var interval: Int? { pattern?.integer("OPFRecurrencePatternInterval") }
    public var dayOfMonth: Int? { pattern?.integer("OPFRecurrencePatternDayOfMonth") }
    public var month: Int? { pattern?.integer("OPFRecurrencePatternMonth") }
    public var week: Int? { pattern?.integer("OPFRecurrencePatternWeek") }

    public var weekdays: Set<Weekday> {
        guard let days = pattern?.child("OPFRecurrencePatternDaysOfWeek") else {
            return []
        }
        let isSet = { (name: String) in days.flag(name) ?? false }
        return Set(Weekday.allCases.filter { day in
            let isWeekend = day == .saturday || day == .sunday
            return isSet(day.rawValue) || isSet("allDays") || isSet(isWeekend ? "weekenddays" : "weekdays")
        })
    }

    public var startDate: Date? { element.date("OPFRecurrenceCopyStartDate") }
    /// The end, or nil if the item repeats without one.
    public var endDate: Date? { element.flag("OPFRecurrenceHasEndDate") == false ? nil : element.date("OPFRecurrenceCopyEndDate") }
    public var occurrenceCount: Int? { element.integer("OPFRecurrenceGetOccurenceCount") }
}

// MARK: - Contacts

/// A contact in an address book.
public struct OlmContact: Sendable {
    public struct PostalAddress: Sendable, Hashable {
        public let street, city, state, postalCode, country: String?

        public var isEmpty: Bool {
            return street == nil && city == nil && state == nil && postalCode == nil && country == nil
        }
    }

    public enum Place: String, Sendable, Hashable, CaseIterable {
        case business = "Business"
        case home = "Home"
        case other = "Other"
    }

    public enum Phone: String, Sendable, Hashable, CaseIterable {
        case main = "OPFContactMainPhone"
        case business = "OPFContactCopyBusinessPhone"
        case business2 = "OPFContactCopyBusinessPhone2"
        case businessFax = "OPFContactCopyBusinessFax"
        case mobile = "OPFContactCopyCellPhone"
        case home = "OPFContactCopyHomePhone"
        case home2 = "OPFContactCopyHomePhone2"
        case homeFax = "OPFContactCopyHomeFax"
        case other = "OPFContactCopyOtherPhone"
        case otherFax = "OPFContactCopyOtherFax"
        case assistant = "OPFContactCopyAssistantPhone"
        case pager = "OPFContactCopyPager"
        case radio = "OPFContactCopyRadioPhone"
        case custom1 = "OPFContactCopyCustomPhone1"
        case custom2 = "OPFContactCopyCustomPhone2"
        case custom3 = "OPFContactCopyCustomPhone3"
        case custom4 = "OPFContactCopyCustomPhone4"
    }

    public let element: OlmElement

    private func value(_ name: String) -> String? {
        return element.string("OPFContactCopy" + name)
    }

    public var displayName: String? { value("DisplayName") }
    public var title: String? { value("Title") }
    public var firstName: String? { value("FirstName") }
    public var middleName: String? { value("MiddleName") }
    public var lastName: String? { value("LastName") }
    public var suffix: String? { value("SetNameSuffix") }
    public var nickname: String? { value("NickName") }
    public var company: String? { value("BusinessCompany") }
    public var department: String? { value("BusinessDepartment") }
    public var jobTitle: String? { value("BusinessTitle") }
    public var office: String? { value("BusinessOffice") }
    public var businessHomePage: String? { value("BusinessHomePage") }
    public var personalHomePage: String? { value("HomeWebPage") }
    public var spouse: String? { value("SpousesName") }
    public var children: [String] { element.child("OPFContactCopyChildren")?.children.map(\.text).filter { !$0.isEmpty } ?? [] }
    public var birthday: Date? { element.date("OPFContactCopyBirthday") }
    public var anniversary: Date? { element.date("OPFContactCopyAnniversary") }
    public var modificationDate: Date? { element.date("OPFContactCopyModDate") }
    public var htmlNotes: String? { value("Notes").flatMap { isHTML($0) ? $0 : nil } }
    public var textNotes: String? { value("NotesPlain") ?? value("Notes").flatMap { isHTML($0) ? nil : $0 } }
    public var categories: [OlmCategory] { element.categories("OPFContactCopyCategoryList") }

    /// The email addresses, with the default one first and none twice.
    public var emailAddresses: [String] {
        var seen: Set<String> = []
        return ["DefaultEmailAddress", "EmailAddressList", "EmailAddressList1", "EmailAddressList2"].flatMap(addresses).filter { seen.insert($0.lowercased()).inserted }
    }

    public var instantMessagingAddresses: [String] {
        var seen: Set<String> = []
        return ["DefaultIMAddress", "IMAddressList"].flatMap(addresses).filter { seen.insert($0.lowercased()).inserted }
    }

    private func addresses(_ name: String) -> [String] {
        return element.child("OPFContactCopy" + name)?.children.compactMap { $0.attribute("OPFContactEmailAddressAddress") }.filter { !$0.isEmpty } ?? []
    }

    public func phone(_ phone: Phone) -> String? {
        return element.string(phone.rawValue)
    }

    /// A postal address, or nil if the contact has none for the place.
    public func postalAddress(_ place: Place) -> PostalAddress? {
        let address = PostalAddress(street: value(place.rawValue + "StreetAddress"), city: value(place.rawValue + "City"), state: value(place.rawValue + "State"),
                                    postalCode: value(place.rawValue + "Zip"), country: value(place.rawValue + "Country"))
        return address.isEmpty ? nil : address
    }
}

/// A group of contacts, which Outlook also calls a contact list.
public struct OlmGroup: Sendable {
    public let element: OlmElement

    public var displayName: String? { element.string("OPFGroupCopyDisplayName") }
    public var members: [OlmAddress] { element.addresses("OPFGroupCopyMemberList") }
    public var modificationDate: Date? { element.date("OPFGroupCopyModDate") }
    public var categories: [OlmCategory] { element.categories("OPFGroupCopyCategoryList") }
}

// MARK: - Tasks and notes

/// A task.
public struct OlmTask: Sendable {
    public let element: OlmElement

    public var name: String? { element.string("OPFTaskCopyName") }
    public var startDate: Date? { element.date("OPFTaskCopyStartDateTime") }
    public var dueDate: Date? { element.date("OPFTaskCopyDueDateTime") }
    /// When the task was completed, or nil if it hasn't been.
    public var completedDate: Date? { element.date("OPFTaskCopyCompletedDateTime") }
    public var reminderDate: Date? { element.date("OPFTaskCopyReminderTime") }
    public var modificationDate: Date? { element.date("OPFTaskCopyModDate") }
    /// The priority from 1, the highest, to 5. 3 is normal.
    public var priority: Int? { element.integer("OPFTaskGetPriority") }
    public var htmlBody: String? { element.string("OPFTaskCopyNote").flatMap { isHTML($0) ? $0 : nil } }
    public var textBody: String? { element.string("OPFTaskCopyNotePlain") ?? element.string("OPFTaskCopyNote").flatMap { isHTML($0) ? nil : $0 } }
    public var recurrence: OlmRecurrence? { element.child("OPFTaskCopyRecurrence").map(OlmRecurrence.init) }
    public var categories: [OlmCategory] { element.categories("OPFTaskCopyCategoryList") }
}

/// A note.
public struct OlmNote: Sendable {
    public let element: OlmElement

    public var title: String? { element.string("OPFNoteCopyTitle") }
    public var creationDate: Date? { element.date("OPFNoteCopyCreationDate") }
    public var modificationDate: Date? { element.date("OPFNoteCopyModDate") }
    public var htmlBody: String? { element.string("OPFNoteCopyText").flatMap { isHTML($0) ? $0 : nil } }
    public var textBody: String? { element.string("OPFNoteCopyText").flatMap { isHTML($0) ? nil : $0 } }
}
