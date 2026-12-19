# File import compatibility

Minis replaces SwiftUI `.fileImporter` for file selection with `CopyingDocumentImporter`, a UIKit `UIDocumentPickerViewController` created using `forOpeningContentTypes:asCopy: true`. This follows the local, app-source equivalent of [FileImportFix](https://github.com/huami1314/FileImportFix): choose import/copy semantics explicitly rather than changing UIKit behavior globally with runtime method hooks.

The bridge supports multiple selection, reports cancellation, and returns app-owned URLs. All current consumers synchronously copy or read those URLs in their completion; after the callback, the coordinator removes only URLs whose standardized paths are inside this app's `Documents/Inbox`. External URL/share ingestion remains on Minis' existing `ExternalFileImporter` path, which brackets security-scoped access and coordinates provider reads before copying into the App Group transfer area.

`LSSupportsOpeningDocumentsInPlace` is set to `false` in `Info.plist`. Minis declares imported JSON and backup files as viewer/document types and does not edit them in place; import-copy behavior is the intended contract and also matches the reference project's App-side recommendation for self-signed handoff.

The source/static regression check is `src/ios/MinisTests/Standalone/CopyingDocumentImporterTests.py`. This does not replace an Xcode build or testing on a self-signed device against Files, iCloud Drive, and third-party file providers. No global swizzle/tweak is added, and no arbitrary external file is automatically installed, executed, or trusted.
