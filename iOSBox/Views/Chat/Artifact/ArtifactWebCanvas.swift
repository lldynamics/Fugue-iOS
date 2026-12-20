import SwiftUI
import WebKit
import UIKit

@MainActor @Observable
final class ActiveInlineWebViewLimiter {
    static let shared = ActiveInlineWebViewLimiter()
    static let maxLiveWebViews = 2

    private var activeOrder: [UUID] = []
    private var evictedIDs: Set<UUID> = []

    func registerActive(id: UUID) -> UUID? {
        activeOrder.removeAll { $0 == id }
        activeOrder.append(id)
        evictedIDs.remove(id)
        guard activeOrder.count > Self.maxLiveWebViews else { return nil }
        let evicted = activeOrder.removeFirst()
        evictedIDs.insert(evicted)
        return evicted
    }

    func unregister(id: UUID) {
        activeOrder.removeAll { $0 == id }
        evictedIDs.remove(id)
    }

    func isAllowedLive(id: UUID) -> Bool {
        !evictedIDs.contains(id)
    }
}
@MainActor
enum ArtifactContentRuleListProvider {
    private static let identifier = "iOSBoxOfflineArtifactRulesV2"
    private static let blockRules = """
    [
      {"trigger":{"url-filter":"^https?://"},"action":{"type":"block"}},
      {"trigger":{"url-filter":"^wss?://"},"action":{"type":"block"}},
      {"trigger":{"url-filter":"^ftp://"},"action":{"type":"block"}}
    ]
    """
    private static var cached: WKContentRuleList?
    private static var waiters: [(WKContentRuleList?) -> Void] = []
    private static var isLoading = false

    static var cachedList: WKContentRuleList? { cached }

    static func prewarm() {
        load { _ in }
    }

    static func load(completion: @escaping @MainActor (WKContentRuleList?) -> Void) {
        if let cached {
            completion(cached)
            return
        }
        waiters.append(completion)
        guard !isLoading else { return }
        isLoading = true

        guard let store = WKContentRuleListStore.default() else {
            finish(with: nil)
            return
        }
        store.lookUpContentRuleList(forIdentifier: identifier) { existing, _ in
            Task { @MainActor in
                if let existing {
                    finish(with: existing)
                    return
                }
                let compiled = try? await store.compileContentRuleList(
                    forIdentifier: identifier,
                    encodedContentRuleList: blockRules
                )
                finish(with: compiled)
            }
        }
    }

    private static func finish(with list: WKContentRuleList?) {
        cached = list
        isLoading = false
        let pending = waiters
        waiters.removeAll()
        for waiter in pending {
            waiter(list)
        }
    }
}

struct SandboxedArtifactWebView: UIViewRepresentable {
    let html: String
    let allowsJavaScript: Bool
    var exportHandle: ArtifactWebViewExportHandle? = nil

    func makeCoordinator() -> Coordinator {
        Coordinator(exportHandle: exportHandle)
    }

    func makeUIView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.defaultWebpagePreferences.allowsContentJavaScript = allowsJavaScript
        config.userContentController.addUserScript(WKUserScript(
            source: ArtifactDocumentBuilder.webrtcGuardJS,
            injectionTime: .atDocumentStart,
            forMainFrameOnly: false
        ))
        let coordinator = context.coordinator
        if let precompiled = ArtifactContentRuleListProvider.cachedList {
            config.userContentController.add(precompiled)
            coordinator.ruleListInstalled = true
        }

        let webView = WKWebView(frame: CGRect(x: 0, y: 0, width: 380, height: 480), configuration: config)
        webView.navigationDelegate = coordinator
        webView.uiDelegate = coordinator
        webView.allowsLinkPreview = false
        webView.isOpaque = false
        webView.backgroundColor = .clear
        webView.scrollView.backgroundColor = .clear
        webView.scrollView.contentInsetAdjustmentBehavior = .never
        exportHandle?.attach(webView)

        let initialHTML = html
        if coordinator.ruleListInstalled {
            coordinator.loadedHTML = initialHTML
            coordinator.allowNextLoadHTML = true
            webView.loadHTMLString(initialHTML, baseURL: URL(string: "about:blank"))
        } else {
            ArtifactContentRuleListProvider.load { [weak webView, weak coordinator] list in
                guard let webView, let coordinator, webView.navigationDelegate === coordinator else { return }
                // Fail closed: never load untrusted markup without the network-blocking rule list.
                guard let list else {
                    coordinator.exportHandle?.markFailed()
                    return
                }
                webView.configuration.userContentController.add(list)
                coordinator.ruleListInstalled = true
                let targetHTML = coordinator.pendingHTML ?? initialHTML
                coordinator.loadedHTML = targetHTML
                coordinator.allowNextLoadHTML = true
                webView.loadHTMLString(targetHTML, baseURL: URL(string: "about:blank"))
            }
        }
        return webView
    }

    static func dismantleUIView(_ uiView: WKWebView, coordinator: Coordinator) {
        uiView.navigationDelegate = nil
        uiView.uiDelegate = nil
        uiView.stopLoading()
        coordinator.pendingHTML = nil
        coordinator.exportHandle = nil
    }

    func updateUIView(_ uiView: WKWebView, context: Context) {
        context.coordinator.exportHandle = exportHandle
        exportHandle?.attach(uiView)
        uiView.allowsLinkPreview = false
        uiView.configuration.defaultWebpagePreferences.allowsContentJavaScript = allowsJavaScript
        if context.coordinator.ruleListInstalled {
            if context.coordinator.loadedHTML != html {
                context.coordinator.loadedHTML = html
                context.coordinator.allowNextLoadHTML = true
                uiView.loadHTMLString(html, baseURL: URL(string: "about:blank"))
            }
        } else {
            context.coordinator.pendingHTML = html
        }
    }

    final class Coordinator: NSObject, WKNavigationDelegate, WKUIDelegate {
        var exportHandle: ArtifactWebViewExportHandle?
        var ruleListInstalled = false
        var loadedHTML: String?
        var pendingHTML: String?
        var allowNextLoadHTML = false

        init(exportHandle: ArtifactWebViewExportHandle?) {
            self.exportHandle = exportHandle
        }

        static func shouldAllowNavigation(
            url: URL?,
            navigationType: WKNavigationType,
            isMainFrame: Bool,
            allowInitialAboutBlank: inout Bool
        ) -> Bool {
            guard isMainFrame,
                  navigationType == .other,
                  allowInitialAboutBlank,
                  url?.absoluteString.lowercased() == "about:blank" else {
                return false
            }
            allowInitialAboutBlank = false
            return true
        }

        func webView(
            _ webView: WKWebView,
            decidePolicyFor navigationAction: WKNavigationAction
        ) async -> WKNavigationActionPolicy {
            let isMain = navigationAction.targetFrame?.isMainFrame ?? false
            return Self.shouldAllowNavigation(
                url: navigationAction.request.url,
                navigationType: navigationAction.navigationType,
                isMainFrame: isMain,
                allowInitialAboutBlank: &allowNextLoadHTML
            ) ? .allow : .cancel
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            let handle = exportHandle
            Task { @MainActor in
                handle?.markReady()
            }
        }

        func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
            loadedHTML = nil
            let handle = exportHandle
            Task { @MainActor in
                handle?.markFailed()
            }
        }

        func webView(
            _ webView: WKWebView,
            createWebViewWith configuration: WKWebViewConfiguration,
            for navigationAction: WKNavigationAction,
            windowFeatures: WKWindowFeatures
        ) -> WKWebView? {
            nil
        }

        func webView(
            _ webView: WKWebView,
            decideMediaCapturePermissionsFor origin: WKSecurityOrigin,
            initiatedBy frame: WKFrameInfo,
            type: WKMediaCaptureType
        ) async -> WKPermissionDecision {
            .deny
        }

        func webView(
            _ webView: WKWebView,
            requestDeviceOrientationAndMotionPermissionFor origin: WKSecurityOrigin,
            initiatedByFrame frame: WKFrameInfo
        ) async -> WKPermissionDecision {
            .deny
        }
    }
}

struct LimitedInlineArtifactPreview: View {
    let language: String
    let code: String
    @State private var previewID = UUID()
    @State private var isLiveActive = false
    @State private var showFullscreen = false
    private let limiter = ActiveInlineWebViewLimiter.shared

    var body: some View {
        Group {
            if isLiveActive && limiter.isAllowedLive(id: previewID) {
                SandboxedArtifactWebView(
                    html: ArtifactDocumentBuilder.htmlDocument(language: language, code: code),
                    allowsJavaScript: ArtifactDocumentBuilder.allowsJavaScript(for: language)
                )
                .frame(height: 230)
                .background(Color(.systemBackground))
            } else {
                VStack(spacing: DS.Spacing.sm) {
                    Image(systemName: "sparkles.rectangle.stack")
                        .font(.title3)
                        .foregroundStyle(.secondary)
                    Text("已暂停离屏网页预览以节省内存")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    HStack(spacing: DS.Spacing.sm) {
                        Button("激活预览") {
                            _ = limiter.registerActive(id: previewID)
                            isLiveActive = true
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.mini)

                        Button("全屏查看") {
                            showFullscreen = true
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.mini)
                    }
                }
                .frame(maxWidth: .infinity)
                .frame(height: 140)
                .background(DS.Surface.subtle)
            }
        }
        .onAppear {
            _ = limiter.registerActive(id: previewID)
            isLiveActive = true
        }
        .onDisappear {
            limiter.unregister(id: previewID)
            isLiveActive = false
        }
        .sheet(isPresented: $showFullscreen) {
            ArtifactPreviewSheet(language: language, code: code)
        }
    }
}
