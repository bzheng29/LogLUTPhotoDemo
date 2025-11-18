import SwiftUI
import UniformTypeIdentifiers

struct LUTDocumentPicker: UIViewControllerRepresentable {
    var onPick: (URL) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(onPick: onPick)
    }

    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        let cubeType = UTType(filenameExtension: "cube") ?? .data
        let controller = UIDocumentPickerViewController(forOpeningContentTypes: [cubeType])
        controller.delegate = context.coordinator
        controller.allowsMultipleSelection = false
        return controller
    }

    func updateUIViewController(_ uiViewController: UIDocumentPickerViewController, context: Context) {}

    final class Coordinator: NSObject, UIDocumentPickerDelegate {
        private let onPick: (URL) -> Void

        init(onPick: @escaping (URL) -> Void) {
            self.onPick = onPick
        }

        func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
            guard let url = urls.first else { return }
            let accessGranted = url.startAccessingSecurityScopedResource()
            defer {
                if accessGranted {
                    url.stopAccessingSecurityScopedResource()
                }
            }

            let fileManager = FileManager.default
            let tempURL = fileManager.temporaryDirectory.appendingPathComponent(url.lastPathComponent)
            try? fileManager.removeItem(at: tempURL)
            do {
                try fileManager.copyItem(at: url, to: tempURL)
                onPick(tempURL)
            } catch {
                // Swallow copy errors for now; production app should display an alert.
            }
        }
    }
}
