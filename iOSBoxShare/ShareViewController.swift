import FugueCore
import FugueLLM
import LocalAuthentication
import notify
import UIKit
import SwiftUI

final class ShareViewController: UIViewController {
    private var authorization: ShareAuthorizationGrant?
    private var expiryTask: Task<Void, Never>?
    private var authorizationObserver: Int32?
    private var observingContent = false
    private var staging: ShareStaging?
    private var loadTask: Task<Void, Never>?

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemBackground
        let notification = SystemEntryLocation.sharedAuthorizationNotification.rawValue as String
        var token: Int32 = 0
        let status = notify_register_dispatch(notification, &token, .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.recheckAuthorization() }
        }
        if status == NOTIFY_STATUS_OK { authorizationObserver = token }
        ShareStaging.removeExpired()
        startShareFlow()
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        recheckAuthorization()
    }

    private func recheckAuthorization() {
        guard observingContent else { return }
        if authorizationIsCurrent() {
            scheduleExpiry()
            return
        }
        observingContent = false
        authorization = nil
        expiryTask?.cancel()
        loadTask?.cancel()
        staging?.close()
        presentLockedView()
    }

    private func authorizationIsCurrent() -> Bool {
        observingContent && authorization?.isCurrent(
            epoch: SystemEntryLocation.authorizationEpoch,
            deadline: SystemEntryLocation.authorizationDeadline
        ) == true
    }

    private func scheduleExpiry() {
        expiryTask?.cancel()
        guard let expiresAt = authorization?.expiresAt else { return }
        expiryTask = Task { @MainActor [weak self] in
            do { try await Task.sleep(for: .seconds(max(0, expiresAt.timeIntervalSinceNow))) }
            catch { return }
            self?.recheckAuthorization()
        }
    }

    private func startShareFlow() {
        loadTask?.cancel()
        expiryTask?.cancel()
        staging?.close()
        let staging = ShareStaging()
        self.staging = staging
        observingContent = false
        presentContent(AnyView(NavigationStack {
            ProgressView(String(localized: "正在读取分享内容…"))
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("取消") { [weak self] in
                            self?.cancelRequest()
                        }
                    }
                }
        }))
        loadTask = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let epoch = SystemEntryLocation.authorizationEpoch
                let started = Date()
                if SystemEntryLocation.isSharedAppLockEnabled {
                    let context = LAContext()
                    context.localizedFallbackTitle = String(localized: "使用设备密码")
                    var policyError: NSError?
                    if context.canEvaluatePolicy(.deviceOwnerAuthentication, error: &policyError) {
                        let unlocked = try await context.evaluatePolicy(
                            .deviceOwnerAuthentication,
                            localizedReason: String(localized: "解锁「夜奔」以查看你的私人对话与记忆")
                        )
                        guard unlocked else {
                            self.presentLockedView()
                            return
                        }
                    } else {
                        self.presentLockedView(message: policyError?.localizedDescription)
                        return
                    }
                }
                try Task.checkCancellation()
                let input = try await ShareInputLoader.load(extensionContext?.inputItems as? [NSExtensionItem] ?? [], staging: staging)
                try Task.checkCancellation()
                let store = try SystemEntryStore()
                let models = (try? store.models()) ?? []
                authorization = ShareAuthorizationGrant(epoch: epoch, startedAt: started)
                observingContent = true
                guard authorizationIsCurrent() else { recheckAuthorization(); return }
                scheduleExpiry()
                presentContent(AnyView(ReadingComposerView(input: input, models: models, connection: { [weak self] entry in
                    guard self?.authorizationIsCurrent() == true, try store.models().contains(entry) else {
                        throw SystemEntryError.noModel
                    }
                    return try SharedConnectionKeychain().load(id: entry.connectionID)
                }, persist: { [weak self] in
                    guard self?.authorizationIsCurrent() == true else { throw SystemEntryError.unavailable }
                    try store.save($0)
                }, saveDraft: { [weak self] in
                    guard self?.authorizationIsCurrent() == true else { throw SystemEntryError.unavailable }
                    try store.saveDraft($0)
                }, close: { [weak self] _ in
                    self?.completeRequest()
                })))
            } catch is CancellationError {
                staging.close()
                return
            } catch let laError as LAError where laError.code != .passcodeNotSet {
                staging.close()
                let message = (laError.code == .userCancel || laError.code == .systemCancel || laError.code == .appCancel)
                    ? nil
                    : laError.localizedDescription
                presentLockedView(message: message)
            } catch {
                staging.close()
                presentContent(AnyView(NavigationStack {
                    ContentUnavailableView(String(localized: "无法处理分享"), systemImage: "exclamationmark.triangle",
                                           description: Text(error.localizedDescription))
                        .toolbar { Button("完成") { [weak self] in self?.completeRequest() } }
                }))
            }
        }
    }

    private func presentLockedView(message: String? = nil) {
        presentContent(AnyView(NavigationStack {
            ContentUnavailableView {
                Label("夜奔已锁定", systemImage: "lock.fill")
            } description: {
                if let message, !message.isEmpty {
                    Text(verbatim: message)
                } else {
                    Text("身份验证已取消，轻点下方按钮重试。")
                }
            } actions: {
                Button("重试") { [weak self] in self?.startShareFlow() }
                    .buttonStyle(.borderedProminent)
            }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { [weak self] in self?.cancelRequest() }
                }
            }
        }))
    }

    private func completeRequest() {
        observingContent = false
        expiryTask?.cancel()
        staging?.close()
        extensionContext?.completeRequest(returningItems: nil)
    }

    private func cancelRequest() {
        loadTask?.cancel()
        observingContent = false
        expiryTask?.cancel()
        staging?.close()
        loadTask = nil
        extensionContext?.cancelRequest(withError: NSError(domain: NSCocoaErrorDomain, code: NSUserCancelledError))
    }

    private func presentContent(_ content: AnyView) {
        children.forEach { child in
            child.willMove(toParent: nil)
            child.view.removeFromSuperview()
            child.removeFromParent()
        }
        let host = UIHostingController(rootView: content)
        addChild(host)
        host.view.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(host.view)
        NSLayoutConstraint.activate([
            host.view.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            host.view.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            host.view.topAnchor.constraint(equalTo: view.topAnchor),
            host.view.bottomAnchor.constraint(equalTo: view.bottomAnchor)
        ])
        host.didMove(toParent: self)
    }

    deinit {
        expiryTask?.cancel()
        loadTask?.cancel()
        staging?.close()
        if let authorizationObserver { notify_cancel(authorizationObserver) }
    }
}
