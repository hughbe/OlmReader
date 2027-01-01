# ``OlmReader``

Reads .olm files, the archives that Outlook for Mac exports.

## Overview

Open an archive with ``OlmFile``, choose one of its folders, and read the folder's items:

```swift
let file = try OlmFile(contentsOf: url)
for account in file.accounts {
    for folder in account.allFolders where folder.kind == .mail {
        print(folder.name, file.itemCount(of: folder))
    }
}
```

Microsoft hasn't published the format. Every item has its ``OlmElement``, for reading the elements that OlmReader has no property for.

## Topics

### Archives

- ``OlmFile``
- ``OlmLimits``
- ``OlmLimitError``
- ``OlmAccount``
- ``OlmFolder``
- ``OlmProblem``
- ``OlmSourceError``
- ``OlmVisitIssue``
- ``OlmDifference``

### Items

- ``OlmItem``
- ``OlmItemID``
- ``OlmMessage``
- ``OlmAppointment``
- ``OlmContact``
- ``OlmGroup``
- ``OlmTask``
- ``OlmNote``

### Values

- ``OlmAddress``
- ``OlmAttachment``
- ``OlmCategory``
- ``OlmFlagStatus``
- ``OlmRecurrence``

### Files

- ``OlmElement``
- ``ZipArchive``
