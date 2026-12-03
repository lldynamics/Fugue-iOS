import SwiftUI

struct PDFOCRJobRow: View {
    let job: PDFOCRJobProgress
    let queue: BackgroundPDFOCRQueue
    let theme: DS.AccentTheme
    @State private var confirmCancel = false

    private var tint: Color {
        switch job.status {
        case .running: theme.readableText
        case .completed: DS.StatusText.success
        case .failed, .noReadableText: DS.StatusText.error
        }
    }

    private var icon: String {
        switch job.status {
        case .running: "doc.text.viewfinder"
        case .completed: "checkmark.circle.fill"
        case .failed, .noReadableText: "exclamationmark.triangle.fill"
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Image(systemName: icon).foregroundStyle(tint).accessibilityHidden(true)
                Text(verbatim: job.bookTitle).font(.subheadline.weight(.semibold))
                Spacer()
                switch job.status {
                case .running:
                    Button("取消") { confirmCancel = true }
                case .completed:
                    Button("完成") { queue.dismissFinished(bookID: job.id) }
                case .failed, .noReadableText:
                    Button("关闭") { queue.dismissFinished(bookID: job.id) }
                }
            }
            .buttonStyle(.borderless)
            .frame(minHeight: DS.TouchTarget.minimum)
            .confirmationDialog(
                "停止后台文字识别？",
                isPresented: $confirmCancel,
                titleVisibility: .visible
            ) {
                Button("停止识别", role: .destructive) { queue.cancel(bookID: job.id) }
                Button("继续识别", role: .cancel) {}
            } message: {
                Text("已识别的 \(job.completedPages) 页会保留，剩余页面可稍后在书架中恢复识别。")
            }

            ProgressView(value: job.fractionCompleted).tint(tint)
            if !job.omittedLegacyPages.isEmpty {
                let pages = job.omittedLegacyPages.map(String.init).joined(separator: ", ")
                Text("为保留旧版书籍的引用与阅读位置，未补入原先缺失的页：\(pages)")
            }
            switch job.status {
            case .running:
                Text("后台渐进 OCR：\(job.completedPages)/\(job.totalPages) 页（可随时开始阅读）")
            case .completed:
                Text("后台 OCR 已完成，新增识别 \(job.recognizedNewPages) 页")
            case .noReadableText:
                Text("所有页面均已识别，未找到可读文字。")
                Button("重试") { queue.retry(bookID: job.id) }
                    .buttonStyle(.bordered).frame(minHeight: DS.TouchTarget.minimum)
            case let .failed(message, remaining, canRetry):
                Text("文字识别中断，已处理 \(job.completedPages)/\(job.totalPages) 页，后台新增识别 \(job.recognizedNewPages) 页。")
                    .foregroundStyle(tint)
                Text(verbatim: message)
                if !remaining.isEmpty {
                    let pages = IndexSet(remaining).rangeView.map { range in
                        range.count == 1 ? String(range.upperBound) : "\(range.lowerBound + 1)–\(range.upperBound)"
                    }.formatted(.list(type: .and))
                    Text("待处理页：\(pages)")
                }
                if canRetry {
                    Button("继续识别") { queue.retry(bookID: job.id) }
                        .buttonStyle(.bordered).frame(minHeight: DS.TouchTarget.minimum)
                }
            }
        }
        .font(.caption)
        .foregroundStyle(.secondary)
    }
}
