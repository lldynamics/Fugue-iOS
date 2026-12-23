import SwiftUI
import VisionKit
import FugueCore

struct DocumentScannerView: UIViewControllerRepresentable {
    let remainingSlots: Int
    let onScan: @MainActor ([MessageAttachment]) -> Void
    let onError: @MainActor (String) -> Void

    @Environment(\.dismiss) private var dismiss

    static var isSupported: Bool {
        VNDocumentCameraViewController.isSupported
    }

    @MainActor
    static func processPages(count: Int, remainingSlots: Int, load: (Int) -> UIImage) async -> [MessageAttachment] {
        let limit = max(0, min(count, remainingSlots, AttachmentProcessor.maximumAttachmentCount))
        var results: [MessageAttachment] = []
        for index in 0..<limit {
            guard !Task.isCancelled else { break }
            // Read one VisionKit page on the main actor, then encode it before requesting the next.
            let image = autoreleasepool { load(index) }
            let page = await Task.detached(priority: .userInitiated) {
                autoreleasepool {
                    AttachmentProcessor.processImage(image, fileName: "scan-\(index + 1).jpg", quality: .standard)
                }
            }.value
            if let page { results.append(page) }
        }
        return results
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(parent: self)
    }

    func makeUIViewController(context: Context) -> VNDocumentCameraViewController {
        let controller = VNDocumentCameraViewController()
        controller.delegate = context.coordinator
        return controller
    }

    func updateUIViewController(_ uiViewController: VNDocumentCameraViewController, context: Context) {}

    @MainActor
    final class Coordinator: NSObject, @preconcurrency VNDocumentCameraViewControllerDelegate {
        private let remainingSlots: Int
        private let onScan: @MainActor @Sendable ([MessageAttachment]) -> Void
        private let onError: @MainActor @Sendable (String) -> Void
        private let dismissAction: @MainActor @Sendable () -> Void

        @MainActor
        init(parent: DocumentScannerView) {
            remainingSlots = parent.remainingSlots
            let dismiss = parent.dismiss
            let onScan = parent.onScan
            let onError = parent.onError
            self.dismissAction = { dismiss() }
            self.onScan = { onScan($0) }
            self.onError = { onError($0) }
        }

        func documentCameraViewController(
            _ controller: VNDocumentCameraViewController,
            didFinishWith scan: VNDocumentCameraScan
        ) {
            let count = scan.pageCount
            let limit = remainingSlots
            let dismiss = dismissAction
            let handleScan = onScan
            let handleError = onError
            Task { @MainActor in
                let pages = await DocumentScannerView.processPages(count: count, remainingSlots: limit) { scan.imageOfPage(at: $0) }
                dismiss()
                if !pages.isEmpty { handleScan(pages) }
                if count > limit { handleError(AttachmentError.limit.localizedDescription) }
                else if pages.count < count { handleError(AttachmentError.unreadableImage.localizedDescription) }
            }
        }

        func documentCameraViewControllerDidCancel(_ controller: VNDocumentCameraViewController) {
            let dismiss = dismissAction
            Task { @MainActor in
                dismiss()
            }
        }

        func documentCameraViewController(
            _ controller: VNDocumentCameraViewController,
            didFailWithError error: Error
        ) {
            let message = error.localizedDescription
            let dismiss = dismissAction
            let handleError = onError
            Task { @MainActor in
                dismiss()
                handleError(message)
            }
        }
    }
}
