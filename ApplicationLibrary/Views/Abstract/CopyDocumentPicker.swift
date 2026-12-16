#if os(iOS)
    import Foundation
    import SwiftUI
    import UIKit
    import UniformTypeIdentifiers

    /// Presents the system document picker in copy mode.
    ///
    /// SwiftUI's `fileImporter` uses `UIDocumentPickerViewController(forOpeningContentTypes:asCopy: false)`.
    /// A re-signed/self-signed build cannot open provider files in place: tapping a file in the picker
    /// completes nothing. Copy mode puts a readable copy in the app's own container, so the returned
    /// URL needs no security scope. `asCopy: true` is deliberately a literal at the one construction
    /// site, and the gate in `scripts/dev/check_apple_profile_import.py` locks it there.
    public struct CopyDocumentPicker: UIViewControllerRepresentable {
        @Binding var isPresented: Bool
        let allowedContentTypes: [UTType]
        let allowsMultipleSelection: Bool
        let onPick: ([URL]) -> Void

        public init(
            isPresented: Binding<Bool>,
            allowedContentTypes: [UTType],
            allowsMultipleSelection: Bool = false,
            onPick: @escaping ([URL]) -> Void
        ) {
            _isPresented = isPresented
            self.allowedContentTypes = allowedContentTypes
            self.allowsMultipleSelection = allowsMultipleSelection
            self.onPick = onPick
        }

        public func makeCoordinator() -> Coordinator {
            Coordinator(parent: self)
        }

        public func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
            let picker = UIDocumentPickerViewController(
                forOpeningContentTypes: allowedContentTypes,
                asCopy: true
            )
            picker.allowsMultipleSelection = allowsMultipleSelection
            picker.delegate = context.coordinator
            return picker
        }

        public func updateUIViewController(_ controller: UIDocumentPickerViewController, context: Context) {
            context.coordinator.parent = self
            controller.allowsMultipleSelection = allowsMultipleSelection
        }

        public final class Coordinator: NSObject, UIDocumentPickerDelegate {
            var parent: CopyDocumentPicker

            init(parent: CopyDocumentPicker) {
                self.parent = parent
            }

            public func documentPicker(_: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
                let onPick = parent.onPick
                parent.isPresented = false
                DispatchQueue.main.async {
                    onPick(urls)
                }
            }

            public func documentPickerWasCancelled(_: UIDocumentPickerViewController) {
                parent.isPresented = false
            }
        }
    }

    public extension View {
        func copyDocumentPicker(
            isPresented: Binding<Bool>,
            allowedContentTypes: [UTType],
            allowsMultipleSelection: Bool = false,
            onPick: @escaping ([URL]) -> Void
        ) -> some View {
            sheet(isPresented: isPresented) {
                CopyDocumentPicker(
                    isPresented: isPresented,
                    allowedContentTypes: allowedContentTypes,
                    allowsMultipleSelection: allowsMultipleSelection,
                    onPick: onPick
                )
            }
        }
    }
#endif
