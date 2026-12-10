import SwiftUI

struct IncrementalSyncButton: View {
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: 4) {
                Label("本次增量推送", systemImage: "icloud.and.arrow.up")
                Text("复用可信快照中的附件和冷归档以节省流量。推送时检查这些文件是否存在，下载时校验内容。")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        }
        .accessibilityIdentifier("sync.incrementalPush")
    }
}
