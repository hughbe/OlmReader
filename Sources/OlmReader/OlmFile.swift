//
//  OlmFile.swift
//  OlmReader
//

import Dispatch
import Foundation

/// An archive that Outlook for Mac exported (.olm).
///
/// Microsoft hasn't published the format. An archive is a ZIP file. Each mail message is an XML file of its own, in a folder
/// with the mail folder's name, and its attachments are files next to it. A calendar's appointments are in one XML file, and
/// so are an address book's contacts, the tasks and the notes.
///
/// ```swift
/// let file = try OlmFile(contentsOf: url)
/// for account in file.accounts {
///     for folder in account.allFolders where folder.kind == .mail {
///         let subjects = file.map(folder) { item, _ in item.title }
///     }
/// }
/// ```
///
/// Opening an archive reads only its list of files. Items are read when they're asked for.
public final class OlmFile: Sendable {
    public enum ReadError: Error, Sendable, Hashable {
        /// The data isn't a ZIP archive.
        case notAnArchive
        /// The ZIP archive has none of the folders that Outlook for Mac writes.
        case notAnOlmFile
        /// The archive has no item with this ID.
        case noSuchItem(OlmItemID)
        /// The file has no XML element.
        case notXML(path: String)
    }

    /// The ZIP archive, for reading its files directly.
    public let archive: ZipArchive
    /// The accounts, with the folders stored on the Mac first.
    public let accounts: [OlmAccount]

    /// Opens an archive. The file is mapped into memory where that's possible, so a large one doesn't have to fit in memory.
    public convenience init(contentsOf url: URL) throws {
        try self.init(contentsOf: url, limits: nil)
    }

    public convenience init(contentsOf url: URL, limits: OlmLimits?) throws {
        try self.init(opening: ZipArchive(contentsOf: url, limits: limits))
    }

    public convenience init(data: Data) throws {
        try self.init(data: data, limits: nil)
    }

    public convenience init(data: Data, limits: OlmLimits?) throws {
        try self.init(opening: ZipArchive(data: data, limits: limits))
    }

    private init(opening open: @autoclosure () throws -> ZipArchive) throws {
        do {
            archive = try open()
        } catch ZipArchive.ReadError.notAnArchive {
            throw ReadError.notAnArchive
        }
        accounts = try OlmFile.readAccounts(archive.entries, limits: archive.limits)
        guard !accounts.isEmpty else {
            throw ReadError.notAnOlmFile
        }
    }

    /// The categories in the archive, each with its colour.
    public func categories() throws -> [OlmCategory] {
        guard let entry = archive["Categories.xml"] else {
            return []
        }
        return try document(entry.path).children.compactMap(OlmCategory.init(attributesOf:))
    }

    // MARK: Items

    /// The number of items in a folder. This reads the start of the folder's XML files, unless it's a mail folder.
    public func itemCount(of folder: OlmFolder) -> Int {
        return folder.kind == .mail ? folder.documentPaths.count : folder.documentPaths.reduce(0) { $0 + itemCount(ofDocument: $1) }
    }

    /// The number of items one of the archive's XML files says it has. A mail message's file has one, and isn't read.
    public func itemCount(ofDocument path: String) -> Int {
        guard !path.contains(OlmFile.messagesFolder + "/") else {
            return 1
        }
        // The root element says how many items it has.
        let start = (try? archive.contents(of: path)).map { Data($0.prefix(256)) }
        return start.flatMap(OlmElement.init(document:))?.attribute("elementCount").flatMap { Int($0) }.map { max($0, 0) } ?? 0
    }

    /// Every item in a folder. For a large folder, `map(_:_:)` uses less memory.
    public func items(in folder: OlmFolder) -> [OlmItem] {
        return map(folder) { item, _ in item }
    }

    /// Reads every item in a folder on several threads and returns what `transform` makes of each, in the archive's order.
    ///
    /// An item isn't kept after `transform` returns, so a folder's items don't all have to fit in memory. Its ID can be used to
    /// read it again. Files that can't be read are left out; `check()` lists them.
    public func map<Value: Sendable>(_ folder: OlmFolder, _ transform: @Sendable (OlmItem, OlmItemID) -> Value) -> [Value] {
        let paths = folder.documentPaths
        let results = Results<[Value]>(count: paths.count)
        // A batch is large enough that starting it costs little compared to reading it.
        let batch = 16
        DispatchQueue.concurrentPerform(iterations: (paths.count + batch - 1) / batch) { iteration in
            for index in iteration * batch..<min((iteration + 1) * batch, paths.count) {
                guard let root = try? document(paths[index]) else {
                    continue
                }
                results.set(root.children.enumerated().compactMap { position, element in
                    OlmItem(element, archive: archive).map { transform($0, OlmItemID(path: paths[index], index: position)) }
                }, at: index)
            }
        }
        return results.values.flatMap { $0 ?? [] }
    }

    /// Reads one item.
    public func item(_ id: OlmItemID) throws -> OlmItem {
        guard archive[id.path] != nil else {
            throw ReadError.noSuchItem(id)
        }
        let items = try document(id.path).children
        guard items.indices.contains(id.index), let item = OlmItem(items[id.index], archive: archive) else {
            throw ReadError.noSuchItem(id)
        }
        return item
    }

    /// The root element of one of the archive's XML files.
    public func document(_ path: String) throws -> OlmElement {
        return try parse(archive.contents(of: path), path: path)
    }

    private func parse(_ data: Data, path: String) throws -> OlmElement {
        guard let root = try OlmElement(document: data, maxNodes: archive.limits?.maxXMLNodes) else {
            throw ReadError.notXML(path: path)
        }
        if let limits = archive.limits {
            for item in root.children {
                for name in ["OPFMessageCopyAttachmentList", "OPFCalendarEventCopyAttachmentList"] {
                    if let list = item.child(name), list.children.count > limits.maxAttachments {
                        throw OlmLimitError.attachments
                    }
                }
            }
        }
        return root
    }

    // MARK: Checking

    /// Reads the whole archive and lists what's wrong with it: files whose contents don't match their CRC-32, XML that's cut
    /// short, item counts that don't match, and attachments that aren't in the archive.
    public func check() -> [OlmProblem] {
        let entries = archive.entries.filter { !$0.isFolder }
        let results = Results<[OlmProblem]>(count: entries.count)
        DispatchQueue.concurrentPerform(iterations: entries.count) { index in
            results.set(problems(in: entries[index]), at: index)
        }
        return results.values.flatMap { $0 ?? [] }
    }

    private func problems(in entry: ZipArchive.Entry) -> [OlmProblem] {
        let contents: Data
        do {
            contents = try archive.contents(of: entry, verifying: true)
        } catch let error as ZipArchive.ReadError {
            return [OlmProblem(path: entry.path, kind: .unreadable(error))]
        } catch {
            return [OlmProblem(path: entry.path, kind: .unreadable(.tooLarge(entry.path)))]
        }
        guard entry.path.hasSuffix(".xml"), !OlmFile.isAttachment(entry.path) else {
            return []
        }
        let root: OlmElement
        do {
            root = try parse(contents, path: entry.path)
        } catch is OlmLimitError {
            return [OlmProblem(path: entry.path, kind: .unreadable(.tooLarge(entry.path)))]
        } catch {
            return [OlmProblem(path: entry.path, kind: .notXML)]
        }
        guard root.isComplete else {
            return [OlmProblem(path: entry.path, kind: .cutShort)]
        }

        var problems: [OlmProblem] = []
        if let stated = root.attribute("elementCount").flatMap({ Int($0) }), stated != root.children.count {
            problems.append(OlmProblem(path: entry.path, kind: .wrongItemCount(stated: stated, found: root.children.count)))
        }
        for attachment in root.children.compactMap({ OlmItem($0, archive: archive) }).flatMap(\.attachments) {
            if let path = attachment.path, archive[path] == nil {
                problems.append(OlmProblem(path: entry.path, kind: .missingAttachment(path: path)))
            }
        }
        return problems
    }

    // MARK: Folders

    private static let messagesFolder = "com.microsoft.__Messages"
    private static let attachmentsFolder = "com.microsoft.__Attachments"

    private static func isAttachment(_ path: String) -> Bool {
        return path.contains("/" + attachmentsFolder + "/")
    }

    /// A folder while the tree is being built.
    private final class Node {
        var paths: [String] = []
        var children: [String: Node] = [:]
        /// The children's names in the archive's order.
        var order: [String] = []
        var kind: OlmFolder.Kind?

        func child(_ name: String, remaining: inout Int) throws -> Node {
            if let child = children[name] {
                return child
            }
            guard remaining > 0 else { throw OlmLimitError.folders }
            remaining -= 1
            let child = Node()
            children[name] = child
            order.append(name)
            return child
        }

        func folder(name: String, path: [String]) -> OlmFolder {
            let path = path + [name]
            let children = order.map { self.children[$0]!.folder(name: $0, path: path) }
            // A folder that has only other folders holds what they do.
            return OlmFolder(name: name, path: path, kind: kind ?? children.first?.kind ?? .mail, children: children, documentPaths: paths)
        }
    }

    private static func readAccounts(_ entries: [ZipArchive.Entry], limits: OlmLimits?) throws -> [OlmAccount] {
        var remaining = limits?.maxFolders ?? Int.max
        let local = Node()
        let accounts = Node()
        var hasLocal = false
        for entry in entries where !isAttachment(entry.path) {
            var names = entry.path.split(separator: "/").map(String.init)
            guard names.count <= (limits?.maxPathComponents ?? Int.max) else { throw OlmLimitError.folders }
            let file = entry.isFolder ? nil : names.popLast()
            guard let top = names.first, top == "Local" || top == "Accounts" else {
                continue
            }
            names.removeFirst()

            var node: Node
            if top == "Local" {
                hasLocal = true
                node = local
            } else if let account = names.first {
                node = try accounts.child(account, remaining: &remaining)
                names.removeFirst()
            } else {
                continue
            }

            let isMail = names.first == messagesFolder
            if isMail {
                names.removeFirst()
            }
            guard !names.isEmpty else {
                continue
            }
            for name in names {
                node = try node.child(name, remaining: &remaining)
                if isMail {
                    node.kind = .mail
                }
            }
            if let file, file.lowercased().hasSuffix(".xml") {
                node.paths.append(entry.path)
                if !isMail {
                    // An address book has contacts and groups.
                    node.kind = OlmFolder.Kind(fileName: file) ?? node.kind
                }
            } else if !isMail, node.kind == nil {
                node.kind = names.first.flatMap(OlmFolder.Kind.init(folderName:))
            }
        }

        func account(_ name: String?, _ node: Node) -> OlmAccount {
            return OlmAccount(name: name, folders: node.order.map { node.children[$0]!.folder(name: $0, path: []) })
        }
        return (hasLocal ? [account(nil, local)] : []) + accounts.order.map { account($0, accounts.children[$0]!) }
    }
}

/// Values set from several threads, each at its own index.
private final class Results<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private(set) var values: [Value?]

    init(count: Int) {
        values = Array(repeating: nil, count: count)
    }

    func set(_ value: Value, at index: Int) {
        lock.lock()
        values[index] = value
        lock.unlock()
    }
}

/// An account in an .olm archive.
public struct OlmAccount: Sendable, Hashable {
    /// The account's name, usually its email address, or nil for the folders stored on the Mac, which Outlook shows as "On My Computer".
    public let name: String?
    /// The top folders: mail folders, and the calendar, address book, tasks and notes.
    public let folders: [OlmFolder]

    /// Every folder, each before the folders in it.
    public var allFolders: [OlmFolder] {
        return folders.flatMap(\.withDescendants)
    }
}

/// A folder in an .olm archive.
public struct OlmFolder: Sendable, Hashable {
    public enum Kind: Sendable, Hashable {
        case mail
        case calendar
        /// Contacts, and groups of them.
        case contacts
        case tasks
        case notes

        init?(fileName: String) {
            switch fileName.lowercased() {
            case "calendar.xml": self = .calendar
            case "contacts.xml", "groups.xml": self = .contacts
            case "tasks.xml": self = .tasks
            case "notes.xml": self = .notes
            default: return nil
            }
        }

        init?(folderName: String) {
            switch folderName {
            case "Calendar": self = .calendar
            case "Address Book": self = .contacts
            case "Tasks": self = .tasks
            case "Notes": self = .notes
            default: return nil
            }
        }
    }

    public let name: String
    /// The names of the folders this one is in, from the account's top folder, and then its own.
    public let path: [String]
    public let kind: Kind
    public let children: [OlmFolder]
    /// The paths of the folder's XML files in the archive.
    public let documentPaths: [String]

    /// This folder, and every folder below it.
    public var withDescendants: [OlmFolder] {
        return [self] + children.flatMap(\.withDescendants)
    }
}

/// Where an item is in an archive. An item has the same ID each time the archive is opened.
public struct OlmItemID: Sendable, Hashable {
    /// The path of the XML file.
    public let path: String
    /// The item's place in the file.
    public let index: Int

    public init(path: String, index: Int) {
        self.path = path
        self.index = index
    }
}

/// Something wrong with a file in an archive.
public struct OlmProblem: Sendable, Hashable, CustomStringConvertible {
    public enum Kind: Sendable, Hashable {
        case unreadable(ZipArchive.ReadError)
        case notXML
        /// The XML ends before its root element does.
        case cutShort
        case wrongItemCount(stated: Int, found: Int)
        case missingAttachment(path: String)
    }

    /// The path of the file.
    public let path: String
    public let kind: Kind

    public var description: String {
        switch kind {
        case let .unreadable(error): return "\(path): \(error)"
        case .notXML: return "\(path): the file has no XML element"
        case .cutShort: return "\(path): the XML ends before its root element does"
        case let .wrongItemCount(stated, found): return "\(path): the file says it has \(stated) items, and has \(found)"
        case let .missingAttachment(attachment): return "\(path): the archive doesn't have the attachment \(attachment)"
        }
    }
}

extension ZipArchive.ReadError: CustomStringConvertible {
    public var description: String {
        switch self {
        case .notAnArchive: return "the data isn't a ZIP archive"
        case let .missing(path): return "the archive has no file \(path)"
        case let .encrypted(path): return "\(path) is encrypted"
        case let .unsupportedMethod(path, method): return "\(path) is compressed with method \(method), which isn't supported"
        case let .damaged(path): return "the data of \(path) is damaged"
        case let .wrongChecksum(path): return "the contents of \(path) don't match their CRC-32"
        case let .tooLarge(path): return "\(path) is larger than the limit"
        }
    }
}
