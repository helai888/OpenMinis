import SwiftUI
import UniformTypeIdentifiers
import UIKit

/// A document picker that asks the provider for an app-owned copy.
///
/// SwiftUI's `.fileImporter` uses the document picker's open/in-place path on
/// some iOS builds. Self-signed Minis installations can then show a picker that
/// dismisses without returning a usable URL. Using UIKit's explicit `asCopy:
/// true` initializer follows the FileImportFix workaround while keeping the
/// behavior local to file-import actions; folder pickers and URL-open routing
/// remain untouched.
struct CopyingDocumentImporter: UIViewControllerRepresentable {
    @Binding var isPresented: Bool
    let allowedContentTypes: [UTType]
    let allowsMultipleSelection: Bool
    let onCompletion: ([URL]?) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(isPresented: $isPresented, onCompletion: onCompletion)
    }

    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        let picker = UIDocumentPickerViewController(
            forOpeningContentTypes: allowedContentTypes,
            asCopy: true
        )
        picker.delegate = context.coordinator
        picker.allowsMultipleSelection = allowsMultipleSelection
        return picker
    }

    func updateUIViewController(_ uiViewController: UIDocumentPickerViewController, context: Context) {
        context.coordinator.isPresented = $isPresented
        context.coordinator.onCompletion = onCompletion
    }

    final class Coordinator: NSObject, UIDocumentPickerDelegate {
        var isPresented: Binding<Bool>
        var onCompletion: ([URL]?) -> Void

        init(isPresented: Binding<Bool>, onCompletion: @escaping ([URL]?) -> Void) {
            self.isPresented = isPresented
            self.onCompletion = onCompletion
        }

        func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
            isPresented.wrappedValue = false
            // All call sites synchronously read or copy the URLs in the
            // completion. Remove UIKit's temporary Inbox copies afterwards so
            // repeated imports do not accumulate files in Documents/Inbox.
            onCompletion(urls)
            Self.removeInboxCopies(urls)
        }

        func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
            isPresented.wrappedValue = false
            onCompletion(nil)
        }

        private static func removeInboxCopies(_ urls: [URL]) {
            let home = URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true).standardizedFileURL.path
            let inboxPrefix = (home.hasSuffix("/") ? home : home + "/") + "Documents/Inbox/"
            let manager = FileManager.default
            for url in urls where url.isFileURL {
                let path = url.standardizedFileURL.path
                guard path.hasPrefix(inboxPrefix) else { continue }
                try? manager.removeItem(at: url)
            }
        }
    }
}

private struct CopyingDocumentImporterModifier: ViewModifier {
    @Binding var isPresented: Bool
    let allowedContentTypes: [UTType]
    let allowsMultipleSelection: Bool
    let onCompletion: ([URL]?) -> Void

    func body(content: Content) -> some View {
        content.sheet(isPresented: $isPresented) {
            CopyingDocumentImporter(
                isPresented: $isPresented,
                allowedContentTypes: allowedContentTypes,
                allowsMultipleSelection: allowsMultipleSelection,
                onCompletion: onCompletion
            )
            .ignoresSafeArea()
        }
    }
}

extension View {
    /// Presents UIDocumentPicker in copy mode, returning URLs owned by Minis.
    func copyingDocumentImporter(
        isPresented: Binding<Bool>,
        allowedContentTypes: [UTType],
        allowsMultipleSelection: Bool = false,
        onCompletion: @escaping ([URL]?) -> Void
    ) -> some View {
        modifier(CopyingDocumentImporterModifier(
            isPresented: isPresented,
            allowedContentTypes: allowedContentTypes,
            allowsMultipleSelection: allowsMultipleSelection,
            onCompletion: onCompletion
        ))
    }
}
