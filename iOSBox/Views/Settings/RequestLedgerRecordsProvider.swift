import SwiftData
import SwiftUI

/// Keep the detail list live without turning pagination or a filter into a statistics limit.
struct RequestLedgerRecordsProvider<Content: View>: View {
    private struct Load: Equatable {
        let scope: LedgerScope
        let container: ObjectIdentifier
        let version: UInt
    }

    @Environment(\.modelContext) private var context
    @Query private var page: [RequestRecord]
    @State private var report: LedgerReport?
    @State private var completed: Load?
    @State private var version: UInt = 0
    @State private var failed = false

    let scope: LedgerScope
    let content: ([RequestRecord], LedgerReport) -> Content

    init(scope: LedgerScope, limit: Int, @ViewBuilder content: @escaping ([RequestRecord], LedgerReport) -> Content) {
        self.scope = scope
        self.content = content
        _page = Query(scope.descriptor(detailLimit: limit))
    }

    var body: some View {
        let load = Load(scope: scope, container: ObjectIdentifier(context.container), version: version)
        Group {
            if completed?.scope != load.scope || completed?.container != load.container {
                ProgressView()
            } else if failed {
                ContentUnavailableView {
                    Label("暂时无法读取用量记录", systemImage: "exclamationmark.triangle")
                } actions: {
                    Button("重试") { version &+= 1 }
                }
            } else if let report {
                content(page, report)
            } else {
                ProgressView()
            }
        }
        .task(id: load) {
            do {
                if load.version != 0 { try await Task.sleep(for: .milliseconds(80)) }
                let result = try await LedgerReport.load(scope: load.scope, container: context.container)
                try Task.checkCancellation()
                report = result
                completed = load
                failed = false
            } catch {
                if !Task.isCancelled {
                    completed = load
                    failed = true
                }
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .fugueLedgerPricesCommitted).receive(on: RunLoop.main)) { event in
            if let source = event.object as? ModelContainer, source === context.container { version &+= 1 }
        }
        .onReceive(NotificationCenter.default.publisher(for: ModelContext.didSave).receive(on: RunLoop.main)) { event in
            if event.affectsModels(["RequestRecord", "PracticeMeterRecord"], in: context.container) { version &+= 1 }
        }
    }
}
