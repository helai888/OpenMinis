#!/usr/bin/env python3
"""Source checks for the FileImportFix-style copy-mode document picker."""
from pathlib import Path
import plistlib

ROOT = Path(__file__).resolve().parents[2]
component = (ROOT / "Shared/CopyingDocumentImporter.swift").read_text()
project = (ROOT / "Minis.xcodeproj/project.pbxproj").read_text()
views = [
    ROOT / "Views/Chat/AIChatView/AIChatView.swift",
    ROOT / "Views/Settings/BackupRestoreView.swift",
    ROOT / "Views/Settings/EnvironmentVariablesView.swift",
    ROOT / "Views/Providers/AddProviderView.swift",
    ROOT / "Views/Providers/ProviderInstancesView.swift",
]
assert "UIDocumentPickerViewController" in component
assert "forOpeningContentTypes: allowedContentTypes" in component
assert "asCopy: true" in component
assert "UIDocumentPickerDelegate" in component
assert "documentPickerWasCancelled" in component
assert "allowsMultipleSelection" in component
assert "Documents/Inbox/" in component
assert "removeItem(at: url)" in component
info = plistlib.loads((ROOT / "Info.plist").read_bytes())
assert info.get("LSSupportsOpeningDocumentsInPlace") is False
assert "CopyingDocumentImporter.swift" in project
assert "CopyingDocumentImporter.swift in Sources" in project
for path in views:
    text = path.read_text()
    assert ".copyingDocumentImporter(" in text, path
    assert ".fileImporter(" not in text, path
external = (ROOT / "Shared/ExternalFileImporter.swift").read_text()
assert "startAccessingSecurityScopedResource" in external
assert "NSFileCoordinator" in external
assert "SharedContainerStore.savePendingShare" in external
print("copy-mode UIDocumentPicker component: PASS")
print("all five file import views use app-owned copies: PASS")
print("external URL/share path remains coordinated and sandbox-copies: PASS")
print("This is source/static validation only; no Xcode/device claim.")
