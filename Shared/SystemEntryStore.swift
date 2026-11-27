import Foundation
import Security

enum SystemEntryError: LocalizedError {
    case unavailable, noModel, invalidInput, pdfLimit, timeout, storage, importFailed, credentials(OSStatus)
    var errorDescription: String? {
        switch self {
        case .unavailable: return String(localized: "共享空间不可用，请检查主 App 与分享扩展的 App Group 签名配置。")
        case .noModel: return String(localized: "没有可用模型，请先在「夜奔」的服务商设置中启用模型与系统分享。")
        case .invalidInput: return String(localized: "请提供文字、网页链接、图片或有效的 PDF 文件。")
        case .pdfLimit: return String(localized: "每次可分享一个 PDF，原文件上限为 16 MB。")
        case .timeout: return String(localized: "分享处理已超时，已保留收到的内容。可回到「夜奔」查看并重答。")
        case .storage: return String(localized: "结果保存失败，请保留当前窗口并重试。")
        case .importFailed: return String(localized: "部分分享结果尚未导入，将在下次打开时重试。")
        case .credentials: return String(localized: "共享钥匙串不可用，请解锁设备并在主 App 中重新启用系统分享。")
        }
    }
}

enum SystemEntryLocation {
    static var groupID: String {
        Bundle.main.object(forInfoDictionaryKey: "IOSBoxAppGroup") as? String ?? "group.com.iosbox.app"
    }

    static var isSharedAppLockEnabled: Bool {
        UserDefaults(suiteName: groupID)?.bool(forKey: "com.iosbox.sharedAppLockEnabled.v1") == true
    }

    static func sharedDirectory() throws -> URL {
        guard let url = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: groupID) else {
            throw SystemEntryError.unavailable
        }
        return url.appendingPathComponent("SystemEntries", isDirectory: true)
    }
}

/// Only this manifest goes into the shared file container. Endpoints, headers and keys
/// are kept together in the shared Keychain, so even URL query credentials stay off disk.
struct SharedModelEntry: Codable, Hashable, Identifiable {
    var target: ResolvedModelTarget
    var spec: ModelSpec
    var connectionID: UUID
    var id: String { target.id }
}

struct SharedConnection: Codable, Equatable {
    var baseURL: String
    var apiKey: String
    var extraAPIKeys: [String]? = nil
    var idleTimeoutSeconds: Int? = nil
    var headers: [CustomHeader]

    var allAPIKeys: [String] {
        var result: [String] = []
        var seen = Set<String>()
        for raw in [apiKey] + (extraAPIKeys ?? []) {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty && seen.insert(trimmed).inserted {
                result.append(trimmed)
            }
        }
        return result
    }

    func request(for entry: SharedModelEntry, text: String, systemPrompt: String,
                 attachments: [MessageAttachment] = []) throws -> LLMChatRequest {
        guard !allAPIKeys.isEmpty || headers.contains(where: {
            $0.isEnabled && CustomHeader.looksSensitive($0.key) && !$0.value.isEmpty
        }) || NetworkLocation.isLocalOrPrivate(baseURL: baseURL) else {
            throw LLMError.missingAPIKey(entry.target.providerName)
        }
        let customTimeout = idleTimeoutSeconds.flatMap { $0 > 0 ? TimeInterval($0) : nil }
        return LLMChatRequest(providerName: entry.target.providerName, protocolType: entry.target.protocolType,
                              baseURL: baseURL, apiKey: apiKey, apiKeys: extraAPIKeys ?? [], customHeaders: headers,
                              modelID: entry.target.modelID, supportsReasoning: entry.spec.supportsReasoning,
                              systemPrompt: systemPrompt,
                              messages: [.init(role: .user, content: text, attachments: attachments)],
                              temperature: nil, topP: 1, maxOutputTokens: nil,
                              enableThinking: false, thinkingBudgetTokens: 0,
                              idleTimeoutSeconds: customTimeout)
    }
}

struct SharedConnectionKeychain {
    var groupID = SystemEntryLocation.groupID
    private let service = "com.iosbox.system-entry-connections"

    private func query(_ id: UUID) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
         kSecAttrAccount as String: id.uuidString, kSecAttrAccessGroup as String: groupID]
    }

    func save(_ connection: SharedConnection, id: UUID) throws {
        let encoded = try JSONEncoder().encode(connection)
        let matchQuery = query(id)
        var addQuery = matchQuery
        addQuery[kSecValueData as String] = encoded
        addQuery[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        var status = SecItemAdd(addQuery as CFDictionary, nil)
        if status == errSecDuplicateItem {
            let attributes: [String: Any] = [
                kSecValueData as String: encoded,
                kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            ]
            status = SecItemUpdate(matchQuery as CFDictionary, attributes as CFDictionary)
        }
        guard status == errSecSuccess else { throw SystemEntryError.credentials(status) }
    }

    func load(id: UUID) throws -> SharedConnection {
        var q = query(id)
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var value: AnyObject?
        let status = SecItemCopyMatching(q as CFDictionary, &value)
        guard status == errSecSuccess, let data = value as? Data else { throw SystemEntryError.credentials(status) }
        return try JSONDecoder().decode(SharedConnection.self, from: data)
    }

    func delete(id: UUID) { SecItemDelete(query(id) as CFDictionary) }

    func sweep(retaining activeIDs: Set<UUID>) {
        let q: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccessGroup as String: groupID,
            kSecReturnAttributes as String: true,
            kSecMatchLimit as String: kSecMatchLimitAll
        ]
        var result: AnyObject?
        let status = SecItemCopyMatching(q as CFDictionary, &result)
        guard status == errSecSuccess, let rows = result as? [[String: Any]] else { return }
        for row in rows {
            guard let account = row[kSecAttrAccount as String] as? String,
                  let uuid = UUID(uuidString: account),
                  !activeIDs.contains(uuid) else { continue }
            delete(id: uuid)
        }
    }
}

/// A local hand-off from the share extension. Its ID also identifies the resulting draft.
struct SharedDraftEntry: Codable {
    var id = UUID()
    var createdAt = Date()
    let title: String
    let text: String
    let attachments: [MessageAttachment]

    init(input: ReadingInput, link: String, question: String) throws {
        let cleanLink = Self.sanitizeSharedLink(link)
        let parts = [question, cleanLink, input.text].map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        text = parts.filter { !$0.isEmpty }.joined(separator: "\n\n")
        attachments = input.attachments
        guard !text.isEmpty || !attachments.isEmpty else { throw SystemEntryError.invalidInput }
        title = String(input.title.prefix(300))
    }

    fileprivate init(id: UUID, createdAt: Date, title: String, text: String, attachments: [MessageAttachment]) {
        self.id = id
        self.createdAt = createdAt
        self.title = title
        self.text = text
        self.attachments = attachments
    }

    static func sanitizeSharedLink(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              var components = URLComponents(string: trimmed),
              let scheme = components.scheme?.lowercased(),
              scheme == "http" || scheme == "https" else {
            return trimmed
        }
        components.user = nil
        components.password = nil
        components.fragment = nil
        return components.string ?? trimmed
    }
}

struct SystemEntryStore {
    let directory: URL
    init(directory: URL) { self.directory = directory }
    init() throws { directory = try SystemEntryLocation.sharedDirectory() }

    func models() throws -> [SharedModelEntry] {
        let url = directory.appendingPathComponent("models.json")
        guard FileManager.default.fileExists(atPath: url.path) else { return [] }
        return try JSONDecoder().decode([SharedModelEntry].self, from: boundedData(url, limit: 2_000_000))
    }

    func saveModels(_ models: [SharedModelEntry]) throws {
        try write(JSONEncoder().encode(models), to: directory.appendingPathComponent("models.json"))
    }

    private var draftInbox: URL { directory.appendingPathComponent("PendingDrafts", isDirectory: true) }

    private func sidecarURL(draftID: UUID, attachmentID: UUID) -> URL {
        draftInbox.appendingPathComponent("\(draftID.uuidString)-\(attachmentID.uuidString).blob")
    }

    func removeDraftFiles(for draftFile: URL) {
        let stem = draftFile.deletingPathExtension().lastPathComponent
        try? FileManager.default.removeItem(at: draftFile)
        guard let all = try? FileManager.default.contentsOfDirectory(at: draftInbox, includingPropertiesForKeys: nil) else { return }
        for candidate in all where candidate.pathExtension == "blob" && candidate.lastPathComponent.hasPrefix(stem + "-") {
            try? FileManager.default.removeItem(at: candidate)
        }
    }

    func saveDraft(_ draft: SharedDraftEntry) throws {
        var slimAttachments: [MessageAttachment] = []
        var writtenSidecars: [URL] = []
        do {
            for var att in draft.attachments {
                if let b64 = att.dataBase64, b64.utf8.count > 512 * 1024,
                   let rawBytes = autoreleasepool(invoking: { Data(base64Encoded: b64) }) {
                    guard rawBytes.count <= ShareInputLoader.maximumSharedPDFBytes else { throw SystemEntryError.storage }
                    let blobURL = sidecarURL(draftID: draft.id, attachmentID: att.id)
                    try write(rawBytes, to: blobURL)
                    writtenSidecars.append(blobURL)
                    att.dataBase64 = "__SIDECAR__:\(att.id.uuidString)"
                }
                slimAttachments.append(att)
            }
            let slimDraft = SharedDraftEntry(
                id: draft.id,
                createdAt: draft.createdAt,
                title: draft.title,
                text: draft.text,
                attachments: slimAttachments
            )
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.withoutEscapingSlashes]
            let data = try encoder.encode(slimDraft)
            guard data.count <= 32 * 1024 * 1024 else { throw SystemEntryError.storage }
            try write(data, to: draftInbox.appendingPathComponent(draft.id.uuidString + ".json"))
        } catch {
            writtenSidecars.forEach { try? FileManager.default.removeItem(at: $0) }
            throw error
        }
    }

    func draftFiles() throws -> [URL] {
        guard FileManager.default.fileExists(atPath: draftInbox.path) else { return [] }
        return try FileManager.default.contentsOfDirectory(at: draftInbox, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "json" }
    }

    func sweepOrphanedDraftBlobs(now: Date = Date(), minimumAge: TimeInterval = 180) {
        guard let all = try? FileManager.default.contentsOfDirectory(
            at: draftInbox,
            includingPropertiesForKeys: [.contentModificationDateKey]
        ) else { return }
        let activeDraftStems = Set(all.filter { $0.pathExtension == "json" }.map { $0.deletingPathExtension().lastPathComponent })
        for candidate in all where candidate.pathExtension == "blob" {
            let name = candidate.deletingPathExtension().lastPathComponent
            let hasParent = activeDraftStems.contains { name.hasPrefix($0 + "-") }
            guard !hasParent else { continue }
            let modified = (try? candidate.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            if now.timeIntervalSince(modified) > minimumAge {
                try? FileManager.default.removeItem(at: candidate)
            }
        }
    }

    func readDraft(_ file: URL) throws -> SharedDraftEntry {
        let entry = try JSONDecoder().decode(SharedDraftEntry.self, from: boundedData(file, limit: 32 * 1024 * 1024))
        guard file.deletingPathExtension().lastPathComponent == entry.id.uuidString else { throw SystemEntryError.importFailed }
        var hydrated: [MessageAttachment] = []
        for var att in entry.attachments {
            if let marker = att.dataBase64, marker.hasPrefix("__SIDECAR__:") {
                let rawID = String(marker.dropFirst("__SIDECAR__:".count))
                guard let attID = UUID(uuidString: rawID), attID == att.id else { throw SystemEntryError.importFailed }
                let blobURL = sidecarURL(draftID: entry.id, attachmentID: attID)
                let bytes = try boundedData(blobURL, limit: ShareInputLoader.maximumSharedPDFBytes)
                att.dataBase64 = autoreleasepool { bytes.base64EncodedString() }
            }
            hydrated.append(att)
        }
        return SharedDraftEntry(
            id: entry.id,
            createdAt: entry.createdAt,
            title: entry.title,
            text: entry.text,
            attachments: hydrated
        )
    }

    func save(_ receipt: ExternalRunReceipt) throws {
        let url = directory.appendingPathComponent("Results", isDirectory: true)
            .appendingPathComponent(receipt.id.uuidString + ".json")
        try write(JSONEncoder().encode(receipt), to: url)
    }

    func receiptBatch(now: Date = Date()) throws -> (entries: [(URL, ExternalRunReceipt)], failed: [URL]) {
        let folder = directory.appendingPathComponent("Results", isDirectory: true)
        guard FileManager.default.fileExists(atPath: folder.path) else { return ([], []) }
        let files = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "json" }.sorted { $0.lastPathComponent < $1.lastPathComponent }
        var entries: [(URL, ExternalRunReceipt)] = []
        var failed: [URL] = []
        for url in files {
            do {
                var receipt = try JSONDecoder().decode(ExternalRunReceipt.self, from: boundedData(url, limit: 12_000_000))
                if receipt.isRunning {
                    // Never import a file that a live extension may still be updating.
                    guard now.timeIntervalSince(receipt.updatedAt) > 180 else { continue }
                    receipt.isRunning = false
                    receipt.error = String(localized: "分享处理被系统中断，已保留收到的内容。")
                    if let last = receipt.records.indices.last {
                        receipt.records[last].statusRaw = RequestStatus.interrupted.rawValue
                    }
                }
                entries.append((url, receipt))
            } catch { failed.append(url) }
        }
        return (entries, failed)
    }

    func receipts(now: Date = Date()) throws -> [(URL, ExternalRunReceipt)] {
        let batch = try receiptBatch(now: now)
        guard batch.failed.isEmpty else { throw SystemEntryError.importFailed }
        return batch.entries
    }

    private func boundedData(_ url: URL, limit: Int) throws -> Data {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let data = try handle.read(upToCount: limit + 1) ?? Data()
        guard data.count <= limit else { throw SystemEntryError.storage }
        return data
    }

    private func write(_ data: Data, to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        var directory = directory
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try directory.setResourceValues(values)
    }
}
