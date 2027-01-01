# OlmReader

A Swift reader for .olm files, the archives that Outlook for Mac exports. It reads mail, attachments, calendars, contacts, tasks and notes.

Microsoft hasn't published the format, so this is based on two archives that Outlook 2016 for Mac wrote. An archive is a ZIP file with an XML file for each message. Elements that OlmReader has no property for can still be read by name.

## Installation

```swift
.package(url: "https://github.com/hughbe/OlmReader", from: "1.0.0")
```

## Usage

```swift
import OlmReader

let file = try OlmFile(contentsOf: url)
for account in file.accounts {
    account.name                        // "anna@example.com", or nil for the folders stored on the Mac
    for folder in account.allFolders {
        folder.path                     // ["Inbox", "Projects"]
        folder.kind                     // .mail, .calendar, .contacts, .tasks or .notes
        for item in file.items(in: folder) {
            if case let .message(message) = item {
                message.subject
                message.from.first?.address
                message.sentDate
                message.htmlBody
                try message.attachments.first?.data()
            }
        }
    }
}
```

On Darwin and Linux, opening a file URL retains the directory and an open file descriptor. Entry reads use offsets. Keep access to the URL for as long as you use the archive or its attachments. Supplying limits also refuses final-component symbolic links.

Use `try file.visit(folder, failed: { issue in ... }) { item, id in ... }` for a serial read with explicit diagnostics. Each XML entry is checksum-verified. Both `map` and `visit` return the same IDs. Unique paths keep their path-and-item IDs. For repeated paths both methods read each occurrence and include its directory index in the ID. A missing attachment is reported and its readable item is still delivered. A failed document is reported and skipped. The visit throws on source changes, cancellation, archive budget exhaustion or errors from either closure. Cancellation is cooperative. The portable decoder checks between entries and around each synchronous Inflate call.

### Large folders

`map(_:_:)` reads a folder's items on several threads and keeps only what you return for each:

```swift
let rows = file.map(folder) { item, id in (id, item.title) }
let item = try file.item(rows[0].0)     // Reads one item again
```

### Other elements

Every item has its XML `element`. The scanner reads what it can of XML that isn't well formed, because Outlook writes some characters that XML doesn't allow.

```swift
message.element.child("OPFMessageGetMentionedMe")?.text
message.element.xml                     // The element as it's written in the archive
```

### Checking an archive

`check()` reads the whole archive and lists files that don't match their CRC-32, XML that's cut short, item counts that don't match, and attachments that aren't in the archive.

### Comparing two archives

`difference(from:)` lists the items that were added, removed, moved to another folder or changed since an older archive of the same mail, with the names of the elements that differ:

```swift
let difference = file.difference(from: older)
for change in difference.changed {
    print(change.newer.title ?? "", change.isMoved, change.fields)
}
```

Outlook names a message's file by its place in its folder, so items are matched by their contents, Message-ID or title and not by path.

### ZIP archives

`ZipArchive` reads any ZIP archive whose files are stored or deflated, including ZIP64 archives. It doesn't read encrypted files.

Names marked as UTF-8 must be valid UTF-8. For unmarked names the reader tries UTF-8 first, then CP437. Local and directory names must match byte for byte.

### Bounded reads

Supply `OlmLimits` to `OlmFile` or `ZipArchive` to verify each entry's CRC-32 and bound directory size, entry count, compressed and decoded bytes, folder depth and count, XML structure and attachments. Choose limits appropriate for your workload. For example, a small preview could use these values.

```swift
let limits = OlmLimits(maxDirectoryBytes: 16 << 20, maxEntries: 50_000,
                       maxEntryBytes: 8 << 20, maxTotalBytes: 256 << 20)
let preview = try OlmFile(contentsOf: url, limits: limits)
```

The total is shared across copies and includes repeated reads, checksum failures and `check()`. The original initializers retain optional verification and no configurable ceilings. Both modes require a complete directory, exact decoded lengths and a complete DEFLATE stream.

### Optional Apple Compression

The default decoder is Inflate on every platform. To opt into Apple's streaming decoder, build the package with `-Xswiftc -DOLMREADER_USE_APPLE_COMPRESSION`. The flag must apply to the OlmReader target itself. The same setting on Linux keeps the portable implementation. Both implementations check the compressed and decoded lengths and follow the same CRC policy.

On systems with Compression and zlib, the opt-in path uses raw DEFLATE through Compression and the system CRC-32. It checks cancellation between blocks. SwiftPM still resolves Inflate for portable builds and for the existing tests. There are no new package dependencies.

```sh
swift test
swift test -Xswiftc -DOLMREADER_USE_APPLE_COMPRESSION
```

## Notes on the format

- Dates are in UTC, though nothing in the XML says so.
- A plain text body is also written into the HTML element. `htmlBody` is nil for those messages.
- An HTML body can name an old charset in a `<meta>` tag. The text is already decoded, so ignore the tag.
- The size written for an attachment is about a third larger than the file. `size` is the file's size in the archive.
- Some numbers are written like `1E0`.
