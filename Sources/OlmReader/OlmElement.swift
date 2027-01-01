//
//  OlmElement.swift
//  OlmReader
//

import Foundation

/// An XML element from an .olm archive, such as an `email` or its `OPFMessageCopySubject`.
///
/// The typed items, such as ``OlmMessage``, read their values from one of these. Use it for the elements they have no property for.
///
/// An element keeps the place of its text in the document, and decodes it when it's asked for. The scanner reads what it can of
/// XML that isn't well formed. Outlook writes some characters that XML doesn't allow, such as control characters from a message.
public struct OlmElement: Sendable {
    private let source: Data
    private let nameRange: Range<Int>
    /// The names and values of the attributes, without the quotation marks.
    private let attributeRanges: [(name: Range<Int>, value: Range<Int>)]
    private let content: Range<Int>
    private let whole: Range<Int>
    public let children: [OlmElement]
    /// Whether the element's end tag was found.
    public let isComplete: Bool

    public var name: String {
        return String(decoding: source[nameRange], as: UTF8.self)
    }

    public var attributes: [String: String] {
        return Dictionary(attributeRanges.map { (String(decoding: source[$0.name], as: UTF8.self), decode($0.value)) }, uniquingKeysWith: { first, _ in first })
    }

    public func attribute(_ name: String) -> String? {
        return attributeRanges.first { source[$0.name].elementsEqual(name.utf8) }.map { decode($0.value) }
    }

    /// The first child with a name.
    public func child(_ name: String) -> OlmElement? {
        return children.first { $0.isNamed(name) }
    }

    func isNamed(_ name: String) -> Bool {
        return nameRange.count == name.utf8.count && source[nameRange].elementsEqual(name.utf8)
    }

    /// The element as it's written in the document, with its tags and everything in it.
    public var xml: Data {
        return source[whole]
    }

    /// The text of an element that has no children, or an empty string for one that has.
    public var text: String {
        return children.isEmpty ? decode(content) : ""
    }

    /// The element's text as a number. Outlook writes some whole numbers as "1E0".
    public var number: Double? {
        return Double(text.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    /// The element's text as a date. The dates in an .olm archive are in UTC, though nothing in the text says so.
    public var date: Date? {
        return OlmDate.parse(text)
    }

    private init(source: Data, element: Open, end: Int, tagEnd: Int, isComplete: Bool) {
        self.source = source
        nameRange = element.name
        attributeRanges = element.attributes
        content = element.contentStart..<max(end, element.contentStart)
        whole = element.name.lowerBound - 1..<max(tagEnd, element.contentStart)
        children = element.children
        self.isComplete = isComplete
    }

    /// Reads an XML document and gives its root element, or nil if it has none.
    public init?(document: Data) {
        try? self.init(document: document, maxNodes: nil)
    }

    init?(document: Data, maxNodes: Int?) throws {
        // The ranges are offsets in the document, so it can't be a slice.
        let source = document.startIndex == 0 ? document : Data(document)
        guard let root = try source.withUnsafeBytes({ try OlmElement.scan($0, source: source, maxNodes: maxNodes) }) else {
            return nil
        }
        self = root
    }

    // MARK: Decoding

    private func decode(_ range: Range<Int>) -> String {
        guard !range.isEmpty else {
            return ""
        }
        return source.withUnsafeBytes { all in
            let bytes = UnsafeRawBufferPointer(rebasing: all[range])
            let needsDecoding = bytes.contains { $0 == UInt8(ascii: "&") || $0 == UInt8(ascii: "<") || $0 == UInt8(ascii: "\r") }
            return needsDecoding ? OlmElement.decode(bytes) : String(decoding: bytes, as: UTF8.self)
        }
    }

    private static func decode(_ bytes: UnsafeRawBufferPointer) -> String {
        var output: [UInt8] = []
        output.reserveCapacity(bytes.count)
        var index = 0
        while index < bytes.count {
            let byte = bytes[index]
            switch byte {
            case UInt8(ascii: "\r"):
                // XML 1.0 2.11: a line break is read as a line feed.
                output.append(UInt8(ascii: "\n"))
                index += index + 1 < bytes.count && bytes[index + 1] == UInt8(ascii: "\n") ? 2 : 1
            case UInt8(ascii: "&"):
                // No reference is longer than "&#x10FFFF;", give or take leading zeros.
                let end = (index + 1..<min(index + 14, bytes.count)).first { bytes[$0] == UInt8(ascii: ";") }
                if let end, let scalar = reference(bytes[index + 1..<end]) {
                    output.append(contentsOf: String(scalar).utf8)
                    index = end + 1
                } else {
                    output.append(byte)
                    index += 1
                }
            case UInt8(ascii: "<"):
                if bytes[index...].starts(with: "<![CDATA[".utf8) {
                    let end = find("]]>", in: bytes, from: index + 9)
                    output.append(contentsOf: bytes[index + 9..<(end ?? bytes.count)])
                    index = end.map { $0 + 3 } ?? bytes.count
                } else {
                    // A comment or a processing instruction.
                    let end = bytes[index...].starts(with: "<!--".utf8) ? find("-->", in: bytes, from: index + 4).map { $0 + 2 }
                        : bytes[index...].firstIndex(of: UInt8(ascii: ">"))
                    index = end.map { $0 + 1 } ?? bytes.count
                }
            default:
                output.append(byte)
                index += 1
            }
        }
        return String(decoding: output, as: UTF8.self)
    }

    private static func reference(_ name: Slice<UnsafeRawBufferPointer>) -> Unicode.Scalar? {
        if name.first == UInt8(ascii: "#") {
            let digits = String(decoding: name.dropFirst(), as: UTF8.self)
            let value = digits.first == "x" || digits.first == "X" ? UInt32(digits.dropFirst(), radix: 16) : UInt32(digits)
            // A surrogate isn't a character.
            return value.map { Unicode.Scalar($0) ?? "\u{FFFD}" }
        }
        switch String(decoding: name, as: UTF8.self) {
        case "amp": return "&"
        case "lt": return "<"
        case "gt": return ">"
        case "quot": return "\""
        case "apos": return "'"
        default: return nil
        }
    }

    // MARK: Scanning

    /// An element whose end tag hasn't been reached.
    private struct Open {
        let name: Range<Int>
        let attributes: [(name: Range<Int>, value: Range<Int>)]
        let contentStart: Int
        var children: [OlmElement] = []
    }

    /// The deepest element in an .olm archive is 7 levels down.
    private static let maximumDepth = 64

    private static func scan(_ bytes: UnsafeRawBufferPointer, source: Data, maxNodes: Int?) throws -> OlmElement? {
        var remaining = maxNodes ?? Int.max
        var open: [Open] = []
        var root: OlmElement?
        /// Ends the innermost element. Its content ends at `end`, and its end tag, if it has one, at `tagEnd`.
        func close(at end: Int, tagEnd: Int? = nil, isComplete: Bool) {
            let closed = OlmElement(source: source, element: open.removeLast(), end: end, tagEnd: tagEnd ?? end, isComplete: isComplete)
            if open.isEmpty {
                root = closed
            } else {
                open[open.count - 1].children.append(closed)
            }
        }

        var position = 0
        while root == nil, let start = find(UInt8(ascii: "<"), in: bytes, from: position), start + 1 < bytes.count {
            try checkCancellation()
            switch bytes[start + 1] {
            case UInt8(ascii: "!"), UInt8(ascii: "?"):
                let terminator = bytes[start...].starts(with: "<![CDATA[".utf8) ? "]]>" : bytes[start...].starts(with: "<!--".utf8) ? "-->" : ">"
                position = find(terminator, in: bytes, from: start + 2).map { $0 + terminator.utf8.count } ?? bytes.count
            case UInt8(ascii: "/"):
                let end = find(UInt8(ascii: ">"), in: bytes, from: start + 2) ?? bytes.count
                let name = nameEnd(in: bytes, from: start + 2)
                // An end tag also ends the elements inside it that have none. One that matches nothing is passed over.
                if let match = open.lastIndex(where: { bytes[$0.name].elementsEqual(bytes[start + 2..<name]) }) {
                    while open.count > match {
                        let isMatch = open.count == match + 1
                        close(at: start, tagEnd: isMatch ? min(end + 1, bytes.count) : nil, isComplete: isMatch)
                    }
                }
                position = min(end + 1, bytes.count)
            default:
                let name = start + 1..<nameEnd(in: bytes, from: start + 1)
                if maxNodes != nil && open.count >= maximumDepth { throw OlmLimitError.xml }
                guard !name.isEmpty, open.count < maximumDepth else {
                    position = start + 1
                    continue
                }
                guard remaining > 0 else { throw OlmLimitError.xml }
                remaining -= 1
                let tag = try attributes(in: bytes, from: name.upperBound, remaining: &remaining)
                open.append(Open(name: name, attributes: tag.attributes, contentStart: tag.end))
                position = tag.end
                if tag.isEmpty {
                    close(at: tag.end, isComplete: true)
                }
            }
        }
        // The document was cut short.
        while !open.isEmpty {
            close(at: bytes.count, isComplete: false)
        }
        return root
    }

    private static func isSpace(_ byte: UInt8) -> Bool {
        return byte == 0x20 || (byte >= 0x09 && byte <= 0x0D)
    }

    private static func nameEnd(in bytes: UnsafeRawBufferPointer, from start: Int) -> Int {
        var end = start
        while end < bytes.count, !isSpace(bytes[end]), bytes[end] != UInt8(ascii: ">"), bytes[end] != UInt8(ascii: "/"),
              bytes[end] != UInt8(ascii: "="), bytes[end] != UInt8(ascii: "<") {
            end += 1
        }
        return end
    }

    /// The attributes of a start tag, where the tag ends, and whether it's an empty element's.
    private static func attributes(in bytes: UnsafeRawBufferPointer, from start: Int, remaining: inout Int) throws
        -> (attributes: [(name: Range<Int>, value: Range<Int>)], end: Int, isEmpty: Bool) {
        var attributes: [(name: Range<Int>, value: Range<Int>)] = []
        var position = start
        while position < bytes.count {
            if position & 4095 == 0 { try checkCancellation() }
            let byte = bytes[position]
            if byte == UInt8(ascii: ">") {
                return (attributes, position + 1, bytes[position - 1] == UInt8(ascii: "/"))
            }
            let name = position..<nameEnd(in: bytes, from: position)
            guard !name.isEmpty else {
                position += 1
                continue
            }
            position = name.upperBound
            while position < bytes.count, isSpace(bytes[position]) || bytes[position] == UInt8(ascii: "=") {
                position += 1
            }
            guard position < bytes.count, bytes[position] == UInt8(ascii: "\"") || bytes[position] == UInt8(ascii: "'") else {
                continue
            }
            let end = find(bytes[position], in: bytes, from: position + 1) ?? bytes.count
            guard remaining > 0 else { throw OlmLimitError.xml }
            remaining -= 1
            attributes.append((name, position + 1..<end))
            position = min(end + 1, bytes.count)
        }
        return (attributes, bytes.count, false)
    }

    private static func find(_ byte: UInt8, in bytes: UnsafeRawBufferPointer, from start: Int) -> Int? {
        guard start < bytes.count, let base = bytes.baseAddress, let found = memchr(base + start, Int32(byte), bytes.count - start) else {
            return nil
        }
        return UnsafeRawPointer(found) - base
    }

    private static func find(_ text: String, in bytes: UnsafeRawBufferPointer, from start: Int) -> Int? {
        let text = Array(text.utf8)
        var position = start
        while let found = find(text[0], in: bytes, from: position) {
            if bytes[found...].starts(with: text) {
                return found
            }
            position = found + 1
        }
        return nil
    }
}

enum OlmDate {
    /// A date such as "2018-06-21T01:46:16", in UTC. A fraction of a second or a "Z" after it is allowed.
    static func parse(_ text: String) -> Date? {
        let bytes = Array(text.trimmingCharacters(in: .whitespacesAndNewlines).utf8)
        guard bytes.count >= 19, bytes[4] == UInt8(ascii: "-"), bytes[7] == UInt8(ascii: "-"), bytes[13] == UInt8(ascii: ":"), bytes[16] == UInt8(ascii: ":") else {
            return nil
        }
        func number(_ range: Range<Int>) -> Int? {
            var value = 0
            for byte in bytes[range] {
                guard byte >= UInt8(ascii: "0"), byte <= UInt8(ascii: "9") else {
                    return nil
                }
                value = value * 10 + Int(byte - UInt8(ascii: "0"))
            }
            return value
        }
        guard let year = number(0..<4), let month = number(5..<7), let day = number(8..<10), let hour = number(11..<13),
              let minute = number(14..<16), let second = number(17..<19), (1...12).contains(month), (1...31).contains(day),
              hour < 24, minute < 60, second <= 60 else {
            return nil
        }

        // The number of days from 1 January 1970, counting years from March so that a leap day is at the end of one.
        let shifted = month <= 2 ? year - 1 : year
        let dayOfYear = (153 * (month > 2 ? month - 3 : month + 9) + 2) / 5 + day - 1
        let days = 365 * shifted + shifted / 4 - shifted / 100 + shifted / 400 + dayOfYear - 719_468
        return Date(timeIntervalSince1970: Double(days) * 86_400 + Double(hour * 3600 + minute * 60 + second))
    }
}
