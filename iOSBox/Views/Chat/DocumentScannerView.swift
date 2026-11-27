import SwiftUI
import VisionKit

struct DocumentScannerView: UIViewControllerRepresentable {
    let onScan: @MainActor ([UIImage]) -> Void
    let onError: @MainActor (String) -> Void

    @Environment(\.dismiss) private var dismiss

    static var isSupported: Bool {
        VNDocumentCameraViewController.isSupported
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

    final class Coordinator: NSObject, VNDocumentCameraViewControllerDelegate {
        private let onScan: @MainActor @Sendable ([UIImage]) -> Void
        private let onError: @MainActor @Sendable (String) -> Void
        private let dismissAction: @MainActor @Sendable () -> Void

        @MainActor
        init(parent: DocumentScannerView) {
            let dismiss = parent.dismiss
            let onScan = parent.onScan
            let onError = parent.onError
            self.dismissAction = { dismiss() }
            self.onScan = { onScan($0) }
            self.onError = { onError($0) }
        }

        nonisolated func documentCameraViewController(
            _ controller: VNDocumentCameraViewController,
            didFinishWith scan: VNDocumentCameraScan
        ) {
            let pages = (0..<scan.pageCount).map { scan.imageOfPage(at: $0) }
            let dismiss = dismissAction
            let handleScan = onScan
            Task { @MainActor in
                dismiss()
                if !pages.isEmpty {
                    handleScan(pages)
                }
            }
        }

        nonisolated func documentCameraViewControllerDidCancel(_ controller: VNDocumentCameraViewController) {
            let dismiss = dismissAction
            Task { @MainActor in
                dismiss()
            }
        }

        nonisolated func documentCameraViewController(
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
