import SwiftUI
import UniformTypeIdentifiers

struct EnglishCoachRecoveryView: View {
    let store: CoachRuntime
    let failure: Error
    @State private var original: OriginalDocument?
    @State private var exporting = false
    @State private var exportError: String?

    var body: some View {
        ContentUnavailableView {
            Label("无法读取学习资料", systemImage: "exclamationmark.triangle")
        } description: {
            VStack {
                Text("原文件已保留。你可以重试或导出原文件。")
                Text(verbatim: exportError ?? failure.localizedDescription)
            }
        } actions: {
            Button("重试") { exportError = nil; store.reload() }
            if let url = store.unreadableFileURL {
                ShareLink(item: url) { Label("导出原文件", systemImage: "square.and.arrow.up") }
                Button("另存原文件并重新建档") {
                    do {
                        original = OriginalDocument(data: try Data(contentsOf: url))
                        exportError = nil
                        exporting = true
                    } catch { exportError = error.localizedDescription }
                }
            }
        }
        .fileExporter(isPresented: $exporting, document: original, contentType: .json,
                      defaultFilename: "Fugue-English-Recovery") { result in
            defer { original = nil }
            do {
                _ = try result.get()
                if let original { try store.resetAfterExport(of: original.data) }
            } catch { exportError = error.localizedDescription }
        }
    }

    private struct OriginalDocument: FileDocument {
        static let readableContentTypes: [UTType] = [.json]
        let data: Data
        init(data: Data) { self.data = data }
        init(configuration: ReadConfiguration) throws {
            guard let contents = configuration.file.regularFileContents else { throw CocoaError(.fileReadUnknown) }
            data = contents
        }
        func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper { FileWrapper(regularFileWithContents: data) }
    }
}
