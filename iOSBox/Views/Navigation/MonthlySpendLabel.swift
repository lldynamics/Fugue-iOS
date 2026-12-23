import SwiftData
import SwiftUI

struct MonthlySpendLabel: View {
    @Environment(\.modelContext) private var context
    @Environment(\.scenePhase) private var scenePhase
    @State private var projection = MonthlySpendProjection()
    @Binding var value: String?
    @State private var refresh = 0
    @State private var needsFullRead = true
    @State private var changed: Set<PersistentIdentifier> = []

    var body: some View {
        Text(verbatim: value ?? "")
            .frame(height: value == nil ? 0 : nil)
            .accessibilityHidden(value == nil)
            .task(id: refresh) {
                let version = refresh
                do {
                    let result = try await projection.text(in: context.container, changed: needsFullRead ? nil : changed)
                    guard !Task.isCancelled, version == refresh else { return }
                    value = result
                    changed.removeAll()
                    needsFullRead = false
                } catch {
                    guard !Task.isCancelled, version == refresh else { return }
                    value = nil
                    needsFullRead = true
                }
            }
            .onChange(of: scenePhase) { _, phase in if phase == .active { reload() } }
            .onChange(of: ObjectIdentifier(context.container)) {
                value = nil
                changed.removeAll()
                reload()
            }
            .onReceive(NotificationCenter.default.workspaceDateChanges) { _ in reload() }
            .onReceive(NotificationCenter.default.publisher(for: .fugueLedgerPricesCommitted).receive(on: RunLoop.main)) { event in
                if let container = event.object as? ModelContainer, container === context.container { reload() }
            }
            .onReceive(NotificationCenter.default.modelSaves(in: context.container)) { event in
                let ids = event.identifiers
                if ids.isEmpty || ids.contains(where: { $0.entityName == "PracticeMeterRecord" }) { reload(); return }
                let records = ids.filter { $0.entityName == "RequestRecord" }
                if !records.isEmpty {
                    changed.formUnion(records)
                    refresh &+= 1
                }
            }
    }

    private func reload() {
        needsFullRead = true
        refresh &+= 1
    }
}
