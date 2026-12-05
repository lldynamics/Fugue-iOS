import SwiftUI
import WebKit
import UIKit

struct DockedArtifactPayload: Equatable, Identifiable {
    let id: UUID
    let language: String
    let code: String

    init(id: UUID = UUID(), language: String, code: String) {
        self.id = id
        self.language = language
        self.code = code
    }
}

struct DetachedArtifactWindowAction {
    let open: @MainActor (DockedArtifactPayload) -> Void
}

extension EnvironmentValues {
    @Entry var openDockedArtifact: ((DockedArtifactPayload) -> Void)? = nil
    @Entry var openDetachedArtifactWindow: DetachedArtifactWindowAction? = nil
}

struct ArtifactDockedCanvasView: View {
    let artifact: DockedArtifactPayload
    var isDetachedWindow: Bool = false
    var followLatest: Binding<Bool>? = nil
    var onPopOutToWindow: (() -> Void)? = nil
    let onClose: () -> Void

    @State private var showSource = false
    @State private var webViewHandle = ArtifactWebViewExportHandle()
    @State private var snapshotFileURL: URL?
    @State private var svgExportURL: URL?
    @State private var svgExportArtifactID: UUID?
    @State private var exportTask: Task<Void, Never>?
    @State private var sharePayload: DockedArtifactSharePayload?
    @State private var isExporting = false
    @State private var exportError: String?
    @State private var showExpandedSheet = false
    @State private var copiedSource = false
    @State private var preferences = AppPreferences.shared

    private struct DockedArtifactSharePayload: Identifiable {
        let id = UUID()
        let url: URL
    }

    private var normalizedLang: String {
        artifact.language.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    private var currentSVG: URL? { svgExportArtifactID == artifact.id ? svgExportURL : nil }

    var body: some View {
        VStack(spacing: 0) {
            headerBar
            Divider()
            contentStage
        }
        .background(DS.Surface.card)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("chat.artifactPanel")
        .onChange(of: artifact, initial: true) { oldValue, newValue in
            if oldValue != newValue {
                cleanupTempFiles()
                webViewHandle = ArtifactWebViewExportHandle()
            }
            prepareSVGExportIfNeeded(for: newValue)
        }
        .onDisappear {
            cleanupTempFiles()
        }
        .sheet(item: $sharePayload) { payload in
            ReplyActivityShareSheet(items: [payload.url])
        }
        .sheet(isPresented: $showExpandedSheet) {
            ArtifactPreviewSheet(language: artifact.language, code: artifact.code)
        }
        .alert(
            "导出失败",
            isPresented: Binding(
                get: { exportError != nil },
                set: { if !$0 { exportError = nil } }
            )
        ) {
            Button("好", role: .cancel) { exportError = nil }
        } message: {
            Text(exportError ?? "")
        }
    }

    private var headerBar: some View {
        HStack(spacing: DS.Spacing.xs) {
            DSBadge(
                text: artifact.language.isEmpty ? "CODE" : artifact.language.uppercased(),
                icon: "sparkles.rectangle.stack",
                style: .accent(preferences.accentTheme)
            )
            .draggable(artifact.code)

            Picker("视图", selection: $showSource) {
                Text("预览").tag(false)
                Text("源码").tag(true)
            }
            .pickerStyle(.segmented)
            .frame(width: 116)

            if let followLatest {
                let isFollowing = followLatest.wrappedValue
                Button {
                    preferences.triggerSelectionHaptic()
                    DS.Motion.withAccessibleAnimation(.snappy(duration: 0.2)) {
                        followLatest.wrappedValue.toggle()
                    }
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: isFollowing ? "arrow.trianglehead.2.clockwise" : "pin")
                            .font(.caption2.weight(.semibold))
                        Text(isFollowing ? String(localized: "跟随最新") : String(localized: "已固定"))
                            .font(.caption.weight(.semibold))
                            .lineLimit(1)
                    }
                    .foregroundStyle(isFollowing ? preferences.accentTheme.readableText : DS.Surface.inkSecondary)
                    .padding(.horizontal, DS.Spacing.sm)
                    .frame(minHeight: 32)
                    .background(
                        isFollowing ? preferences.accentTheme.softFill : DS.Surface.neutralChipFill,
                        in: Capsule()
                    )
                    .overlay(
                        Capsule().strokeBorder(
                            isFollowing ? preferences.accentTheme.tintColor.opacity(0.45) : DS.Surface.hairline,
                            lineWidth: 1
                        )
                    )
                }
                .buttonStyle(.plain)
                .hoverEffect(.highlight)
                .accessibilityLabel(isFollowing ? String(localized: "跟随源对话最新画布") : String(localized: "已固定当前快照"))
                .accessibilityIdentifier("artifact.detached.followLatest")
            }

            Spacer(minLength: 4)

            if webViewHandle.isReady || svgExportURL != nil {
                Menu {
                    if webViewHandle.isReady {
                        Button {
                            exportOnDemandPNG()
                        } label: {
                            Label("导出 PNG 图片", systemImage: "photo")
                        }
                    }
                    if normalizedLang == "mermaid" || svgExportURL != nil {
                        Button {
                            exportOnDemandSVG()
                        } label: {
                            Label("导出 SVG 矢量图", systemImage: "doc.richtext")
                        }
                    }
                    Divider()
                    Button {
                        UIPasteboard.general.string = artifact.code
                        preferences.triggerLightHaptic()
                    } label: {
                        Label("复制代码", systemImage: "doc.on.doc")
                    }
                } label: {
                    Group {
                        if isExporting {
                            ProgressView().controlSize(.small)
                        } else {
                            Image(systemName: "square.and.arrow.up")
                                .font(.footnote.weight(.semibold))
                                .foregroundStyle(DS.Surface.inkSecondary)
                        }
                    }
                    .frame(width: DS.TouchTarget.minimum, height: DS.TouchTarget.minimum)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .hoverEffect(.highlight)
                .disabled(isExporting)
                .accessibilityLabel("导出图表")
            }

            if !isDetachedWindow, let onPopOutToWindow, UIApplication.shared.supportsMultipleScenes {
                Button(action: onPopOutToWindow) {
                    Image(systemName: "uiwindow.split.2x1")
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(DS.Surface.inkSecondary)
                        .frame(width: DS.TouchTarget.minimum, height: DS.TouchTarget.minimum)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .hoverEffect(.highlight)
                .accessibilityLabel("在新窗口打开")
                .accessibilityIdentifier("artifact.docked.popOut")
            }

            if !isDetachedWindow {
                Button {
                    showExpandedSheet = true
                } label: {
                    Image(systemName: "arrow.up.left.and.arrow.down.right")
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(DS.Surface.inkSecondary)
                        .frame(width: DS.TouchTarget.minimum, height: DS.TouchTarget.minimum)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .hoverEffect(.highlight)
                .accessibilityLabel("全屏预览")
                .accessibilityIdentifier("artifact.docked.expand")
            }

            Button(action: onClose) {
                Image(systemName: "xmark")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(DS.Surface.inkSecondary)
                    .frame(width: DS.TouchTarget.minimum, height: DS.TouchTarget.minimum)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .hoverEffect(.highlight)
            .accessibilityLabel("关闭")
            .accessibilityIdentifier("artifact.docked.close")
        }
        .padding(.leading, DS.Spacing.md)
        .padding(.trailing, DS.Spacing.xxs)
        .frame(minHeight: 48)
        .background(DS.Surface.grouped)
    }

    @ViewBuilder
    private var contentStage: some View {
        ZStack {
            ZStack {
                SandboxedArtifactWebView(
                    html: ArtifactDocumentBuilder.htmlDocument(language: artifact.language, code: artifact.code),
                    allowsJavaScript: ArtifactDocumentBuilder.allowsJavaScript(for: artifact.language),
                    exportHandle: webViewHandle
                )
                .id(artifact.id)
                .frame(maxWidth: .infinity, maxHeight: .infinity)

                if webViewHandle.loadFailed {
                    ContentUnavailableView {
                        Label("安全沙箱加载失败", systemImage: "exclamationmark.triangle")
                    } description: {
                        Text("无法初始化离线拦截规则，已切换保护模式。你可以查看或复制源码。")
                    }
                    .background(DS.Surface.canvas)
                } else if !webViewHandle.isReady {
                    ProgressView()
                        .controlSize(.regular)
                        .allowsHitTesting(false)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(DS.Surface.canvas)
            .opacity(showSource ? 0 : 1)
            .allowsHitTesting(!showSource)
            .accessibilityHidden(showSource)

            if showSource {
                ZStack(alignment: .topTrailing) {
                    ScrollView([.horizontal, .vertical]) {
                        Text(SyntaxHighlighter.highlight(code: artifact.code, cacheable: true))
                            .font(.footnote.monospaced())
                            .lineSpacing(3)
                            .padding(14)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .textSelection(.enabled)
                    }

                    Button {
                        UIPasteboard.general.string = artifact.code
                        preferences.triggerLightHaptic()
                        DS.Motion.withAccessibleAnimation(.easeInOut(duration: 0.2)) {
                            copiedSource = true
                        }
                        Task {
                            try? await Task.sleep(for: .seconds(1.6))
                            await MainActor.run {
                                DS.Motion.withAccessibleAnimation(.easeInOut(duration: 0.2)) {
                                    copiedSource = false
                                }
                            }
                        }
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: copiedSource ? "checkmark" : "doc.on.doc")
                            Text(copiedSource ? String(localized: "已复制") : String(localized: "复制代码"))
                        }
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(copiedSource ? .green : .secondary)
                        .padding(.horizontal, 9)
                        .padding(.vertical, 5)
                        .background(.regularMaterial, in: Capsule())
                        .overlay(Capsule().strokeBorder(DS.Surface.hairline, lineWidth: 1))
                    }
                    .buttonStyle(.plain)
                    .hoverEffect(.highlight)
                    .padding(DS.Spacing.sm)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(DS.Surface.card)
            }
        }
    }

    private func prepareSVGExportIfNeeded(for payload: DockedArtifactPayload) {
        let lang = payload.language.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard lang == "svg",
              let data = ArtifactDocumentBuilder.sanitizedSVG(payload.code).data(using: .utf8) else {
            return
        }
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("Fugue-Artifact-\(UUID().uuidString.prefix(8)).svg")
        if (try? data.write(to: url, options: [.atomic, .completeFileProtection])) != nil {
            svgExportURL = url
            svgExportArtifactID = payload.id
        }
    }

    private func cleanupTempFiles() {
        exportTask?.cancel()
        exportTask = nil
        isExporting = false
        sharePayload = nil
        if let snapshotFileURL {
            try? FileManager.default.removeItem(at: snapshotFileURL)
            self.snapshotFileURL = nil
        }
        if let svgExportURL {
            try? FileManager.default.removeItem(at: svgExportURL)
            self.svgExportURL = nil
        }
        svgExportArtifactID = nil
    }

    private func exportOnDemandPNG() {
        isExporting = true
        exportError = nil
        let handle = webViewHandle
        exportTask = Task {
            defer { if !Task.isCancelled { isExporting = false } }
            if let url = await handle.captureSnapshotPNG() {
                guard !Task.isCancelled, handle === webViewHandle else {
                    try? FileManager.default.removeItem(at: url)
                    return
                }
                if let old = snapshotFileURL {
                    try? FileManager.default.removeItem(at: old)
                }
                snapshotFileURL = url
                sharePayload = DockedArtifactSharePayload(url: url)
            } else if !Task.isCancelled {
                exportError = String(localized: "导出 PNG 失败，请确认画布已加载完成后重试。")
            }
        }
    }

    private func exportOnDemandSVG() {
        exportError = nil
        if let existing = currentSVG, FileManager.default.fileExists(atPath: existing.path) {
            sharePayload = DockedArtifactSharePayload(url: existing)
            return
        }
        guard normalizedLang == "mermaid" else { return }
        isExporting = true
        let handle = webViewHandle
        let artifactID = artifact.id
        exportTask = Task {
            defer { if !Task.isCancelled { isExporting = false } }
            if let url = await handle.exportMermaidSVG() {
                guard !Task.isCancelled, handle === webViewHandle else {
                    try? FileManager.default.removeItem(at: url)
                    return
                }
                svgExportURL = url
                svgExportArtifactID = artifactID
                sharePayload = DockedArtifactSharePayload(url: url)
            } else if !Task.isCancelled {
                exportError = String(localized: "导出 SVG 失败，请确认图表已渲染完成后重试。")
            }
        }
    }
}
