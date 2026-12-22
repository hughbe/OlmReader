//
//  OlmDifference.swift
//  OlmReader
//

import Foundation

/// What differs between two archives of the same mail: the items added, removed, moved to another folder or changed.
///
/// Outlook names a message's file by its place in its folder, so the same message can have another path in each archive. Items
/// are matched by what's in them instead:
/// - An item whose fields are all the same is the same item, whatever its path.
/// - Of the rest, two messages with the same Message-ID, or two events with the same UUID, are versions of one item.
/// - Contacts, tasks, notes and most drafts have no ID. Two with the same title in the same folder are versions of one item.
///
/// Fields are compared as they're written in the XML. An attachment is compared by its name, type, size and CRC-32, and not by its
/// path.
public struct OlmDifference: Sendable {
    /// An item in one of the archives.
    public struct Item: Sendable, Hashable {
        public let id: OlmItemID
        /// The account's name, or nil for the folders stored on the Mac.
        public let account: String?
        /// The names of the folders the item is in, from the account's top folder.
        public let folder: [String]
        public let title: String?
    }

    /// An item that's in both archives, in another folder or with other values.
    public struct Change: Sendable, Hashable {
        public let older: Item
        public let newer: Item
        /// The names of the elements whose values differ, such as "OPFMessageGetIsRead", in the newer item's order and then any
        /// that only the older one has.
        public let fields: [String]

        public var isMoved: Bool {
            return older.account != newer.account || older.folder != newer.folder
        }
    }

    /// A folder in one of the archives.
    public struct Folder: Sendable, Hashable {
        public let account: String?
        public let path: [String]
    }

    /// The items only the newer archive has, in its order.
    public let added: [Item]
    /// The items only the older archive has, in its order.
    public let removed: [Item]
    /// The items that were moved or changed, in the newer archive's order.
    public let changed: [Change]
    /// How many items are the same and in the same folder.
    public let unchangedCount: Int
    public let addedFolders: [Folder]
    public let removedFolders: [Folder]

    public var isEmpty: Bool {
        return added.isEmpty && removed.isEmpty && changed.isEmpty && addedFolders.isEmpty && removedFolders.isEmpty
    }
}

extension OlmFile {
    /// Compares this archive with an older one. Every item in both is read, on several threads, but not the attachments' contents.
    ///
    /// Files that can't be read are left out, as `map(_:_:)` does. `check()` lists them.
    public func difference(from older: OlmFile) -> OlmDifference {
        let new = fingerprints()
        let old = older.fingerprints()
        var matchOfNew = [Int?](repeating: nil, count: new.count)
        var isOldMatched = [Bool](repeating: false, count: old.count)

        /// Pairs the items that aren't matched yet and have the same key, in order.
        func match<Key: Hashable>(_ key: (ItemFingerprint) -> Key?) {
            var candidates: [Key: [Int]] = [:]
            // Backwards, so that the first is taken from the end.
            for index in old.indices.reversed() where !isOldMatched[index] {
                if let key = key(old[index]) {
                    candidates[key, default: []].append(index)
                }
            }
            for index in new.indices where matchOfNew[index] == nil {
                if let key = key(new[index]), let found = candidates[key]?.popLast() {
                    matchOfNew[index] = found
                    isOldMatched[found] = true
                }
            }
        }
        // A copy in the same folder is a better match than one elsewhere, and the same item than another version of it.
        match { [$0.place, $0.hash] }
        match { $0.hash }
        match { item in item.identifier.map { [$0, item.place] } }
        match { $0.identifier }
        match { item in item.identifier == nil ? item.titleKey.map { [$0, item.place] } : nil }

        var changed: [OlmDifference.Change] = []
        var added: [OlmDifference.Item] = []
        var unchangedCount = 0
        for (index, item) in new.enumerated() {
            guard let match = matchOfNew[index] else {
                added.append(item.item)
                continue
            }
            let previous = old[match]
            if previous.hash == item.hash, previous.place == item.place {
                unchangedCount += 1
            } else {
                changed.append(OlmDifference.Change(older: previous.item, newer: item.item, fields: item.differingFields(from: previous)))
            }
        }

        func folders(_ file: OlmFile) -> [OlmDifference.Folder] {
            return file.accounts.flatMap { account in account.allFolders.map { OlmDifference.Folder(account: account.name, path: $0.path) } }
        }
        let newFolders = folders(self), oldFolders = folders(older)
        let newSet = Set(newFolders), oldSet = Set(oldFolders)
        return OlmDifference(added: added, removed: old.indices.filter { !isOldMatched[$0] }.map { old[$0].item }, changed: changed, unchangedCount: unchangedCount,
                             addedFolders: newFolders.filter { !oldSet.contains($0) }, removedFolders: oldFolders.filter { !newSet.contains($0) })
    }

    /// Hashes of every item's fields, in the archive's order.
    private func fingerprints() -> [ItemFingerprint] {
        return accounts.flatMap { account in
            account.allFolders.flatMap { folder in
                map(folder) { item, id in ItemFingerprint(item, id: id, account: account.name, folder: folder.path) }
            }
        }
    }
}

/// An item's fields as hashes, so the items of two large archives can be held at once.
///
/// The hashes are 64 bits and seeded for each run, so two different values have the same one by chance about once in 10^19 pairs.
private struct ItemFingerprint: Sendable {
    let item: OlmDifference.Item
    /// The folder.
    let place: Int
    let fields: [(name: String, hash: Int)]
    let hash: Int
    /// The Message-ID or UUID, with the kind of item.
    let identifier: Int?
    /// The kind of item and its title.
    let titleKey: Int?

    init(_ item: OlmItem, id: OlmItemID, account: String?, folder: [String]) {
        self.item = OlmDifference.Item(id: id, account: account, folder: folder, title: item.title)
        var place = Hasher()
        place.combine(account)
        place.combine(folder)
        self.place = place.finalize()

        let element = item.element
        fields = element.children.map { field in
            var hasher = Hasher()
            if field.hasAttachments {
                for attachment in item.attachments {
                    hasher.combine(attachment.name)
                    hasher.combine(attachment.contentType)
                    hasher.combine(attachment.contentId)
                    hasher.combine(attachment.entry?.size)
                    hasher.combine(attachment.entry?.crc32)
                }
            } else {
                field.xml.withUnsafeBytes { hasher.combine(bytes: $0) }
            }
            return (field.name, hasher.finalize())
        }
        // The order of the fields doesn't matter.
        var hasher = Hasher()
        hasher.combine(element.name)
        for field in fields.sorted(by: { ($0.name, $0.hash) < ($1.name, $1.hash) }) {
            hasher.combine(field.name)
            hasher.combine(field.hash)
        }
        hash = hasher.finalize()

        func key(_ text: String?) -> Int? {
            return text.flatMap { $0.isEmpty ? nil : $0 }.map { text in
                var hasher = Hasher()
                hasher.combine(element.name)
                hasher.combine(text)
                return hasher.finalize()
            }
        }
        switch item {
        case let .message(message): identifier = key(message.messageId)
        case let .appointment(event): identifier = key(event.uuid)
        default: identifier = nil
        }
        titleKey = key(item.title)
    }

    func differingFields(from older: ItemFingerprint) -> [String] {
        guard hash != older.hash else {
            return []
        }
        let previous = Dictionary(grouping: older.fields, by: \.name).mapValues { $0.map(\.hash) }
        let current = Dictionary(grouping: fields, by: \.name).mapValues { $0.map(\.hash) }
        var seen = Set<String>()
        return (fields + older.fields).map(\.name).filter { seen.insert($0).inserted && previous[$0] != current[$0] }
    }
}

private extension OlmElement {
    /// Whether it's an item's list of attachments, which has their paths.
    var hasAttachments: Bool {
        return isNamed("OPFMessageCopyAttachmentList") || isNamed("OPFCalendarEventCopyAttachmentList")
    }
}
