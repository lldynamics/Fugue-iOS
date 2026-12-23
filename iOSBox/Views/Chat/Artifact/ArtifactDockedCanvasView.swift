import SwiftUI
import WebKit
import UIKit
import FugueLLM

struct DockedArtifactPayload: Equatable, Identifiable, Sendable {
    let id: UUID
    let language: String
    let code: String

    init(id: UUID = UUID(), language: String, code: String) {
        self.id = id
        self.language = language
        self.code = code
    }
}

/// Preview controls observe the docking threshold without invalidating the whole conversation.
@MainActor @Observable
final class ArtifactDockAvailability {
    var fits = false
}

struct DockedArtifactAction {
    let availability: ArtifactDockAvailability
    let open: @MainActor (DockedArtifactPayload) -> Void
}

struct DetachedArtifactWindowAction {
    let open: @MainActor (DockedArtifactPayload) -> Void
}

extension EnvironmentValues {
    @Entry var activeDockedSource: DockedArtifactPayload? = nil
    @Entry var openDockedArtifact: DockedArtifactAction? = nil
    @Entry var openDetachedArtifactWindow: DetachedArtifactWindowAction? = nil
}

struct ArtifactDockedCanvasView: View {
    let artifact: DockedArtifactPayload
    var isDetachedWindow: Bool = false
    var followLatest: Binding<Bool>? = nil
    var onPopOutToWindow: (() -> Void)? = nil
    let onClose: () -> Void

    @State private var preview: (source: DockedArtifactPayload, html: String)?
    @State private var showSource = false
    @State private var exporter = ArtifactExportController()
    @State private var showExpandedSheet = false
    @State private var copiedSource = false
    @State private var preferences = AppPreferences.shared

    private var normalizedLang: String {
        artifact.language.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    private var currentSVG: URL? { exporter.currentSVG(for: artifact.id) }

    var body: some View {
        VStack(spacing: 0) {
            headerBar
            Divider()
            contentStage
        }
        .background(DS.Surface.card)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("chat.artifactPanel")
        .task(id: artifact) {
            let source = artifact
            if preview?.source == source { return }
            preview = nil
            do { try await Task.sleep(for: .milliseconds(100)) } catch { return }
            let html = await Task.detached(priority: .userInitiated) {
                ArtifactDocumentBuilder.htmlDocument(language: source.language, code: source.code)
            }.value
            if !Task.isCancelled { preview = (source, html) }
        }
        .onChange(of: artifact, initial: true) { oldValue, newValue in
            exporter.cleanup(resetWebView: oldValue != newValue)
            exporter.prepareSVGExport(language: newValue.language, code: newValue.code, artifactID: newValue.id)
        }
        .onDisappear { exporter.cleanup() }
        .artifactExportPresentation(exporter)
        .sheet(isPresented: $showExpandedSheet) {
            ArtifactPreviewSheet(language: artifact.language, code: artifact.code)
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

            if exporter.webViewHandle.isReady || currentSVG != nil {
                Menu {
                    if exporter.webViewHandle.isReady {
                        Button { exporter.exportPNG() } label: {
                            Label("导出 PNG 图片", systemImage: "photo")
                        }
                    }
                    if normalizedLang == "mermaid" || currentSVG != nil {
                        Button { exporter.exportSVG(normalizedLang: normalizedLang, artifactID: artifact.id) } label: {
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
                        if exporter.isExporting {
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
                .disabled(exporter.isExporting)
                .accessibilityLabel("导出图表")
            }

            if !isDetachedWindow, let onPopOutToWindow, UIApplication.shared.supportsMultipleScenes {
                headerIconButton(symbol: "uiwindow.split.2x1", label: "在新窗口打开", id: "artifact.docked.popOut", action: onPopOutToWindow)
            }

            if !isDetachedWindow {
                headerIconButton(symbol: "arrow.up.left.and.arrow.down.right", label: "全屏预览", id: "artifact.docked.expand") {
                    showExpandedSheet = true
                }
            }

            headerIconButton(symbol: "xmark", font: .caption.weight(.semibold), label: "关闭", id: "artifact.docked.close", action: onClose)
        }
        .padding(.leading, DS.Spacing.md)
        .padding(.trailing, DS.Spacing.xxs)
        .frame(minHeight: 48)
        .background(DS.Surface.grouped)
    }

    private func headerIconButton(
        symbol: String,
        font: Font = .footnote.weight(.semibold),
        label: LocalizedStringKey,
        id: String,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(font)
                .foregroundStyle(DS.Surface.inkSecondary)
                .frame(width: DS.TouchTarget.minimum, height: DS.TouchTarget.minimum)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .hoverEffect(.highlight)
        .accessibilityLabel(label)
        .accessibilityIdentifier(id)
    }

    @ViewBuilder
    private var contentStage: some View {
        ZStack {
            ZStack {
                if let preview, preview.source == artifact {
                    SandboxedArtifactWebView(
                        html: preview.html,
                        allowsJavaScript: ArtifactDocumentBuilder.allowsJavaScript(for: artifact.language),
                        exportHandle: exporter.webViewHandle
                    )
                    .id(artifact.id)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                }

                if exporter.webViewHandle.loadFailed {
                    ArtifactSandboxFallbackView()
                } else if !exporter.webViewHandle.isReady {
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
}
