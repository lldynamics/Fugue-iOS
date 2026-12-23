import Darwin
import Foundation
import FugueExtensionShared
import Security

public enum SystemEntryError: LocalizedError, Sendable {
    case unavailable, noModel, invalidInput, retiredSkill, pdfLimit, timeout, storage, importFailed, credentials(OSStatus)
    public var errorDescription: String? {
        switch self {
        case .unavailable: return String(localized: "共享空间不可用，请检查主 App 与分享扩展的 App Group 签名配置。")
        case .noModel: return String(localized: "没有可用模型，请先在「夜奔」的服务商设置中启用模型与系统分享。")
        case .retiredSkill: return String(localized: "该自定义技能已停用，请在快捷指令中重新选择内置技能。")
        case .invalidInput: return String(localized: "请提供文字、网页链接、图片或有效的 PDF 文件。")
        case .pdfLimit: return String(localized: "每次可分享一个 PDF，原文件上限为 16 MB。")
        case .timeout: return String(localized: "分享处理已超时，已保留收到的内容。可回到「夜奔」查看并重答。")
        case .storage: return String(localized: "结果保存失败，请保留当前窗口并重试。")
        case .importFailed: return String(localized: "部分分享结果尚未导入，将在下次打开时重试。")
        case .credentials: return String(localized: "共享钥匙串不可用，请解锁设备并在主 App 中重新启用系统分享。")
        }
    }
}

public enum SystemEntryLocation {
    public static var groupID: String {
        WidgetSnapshotStore.groupID
    }

    public static var sharedAuthorizationNotification: CFNotificationName { CFNotificationName("com.iosbox.share.authorizationChanged" as CFString) }
    public static let authorizationEpochKey = "com.iosbox.share.authorizationEpoch"
    private static let authorizationDeadlineKey = "com.iosbox.share.authorizationDeadline"
    private static var sharedDefaults: UserDefaults? { UserDefaults(suiteName: groupID) }

    public static var authorizationEpoch: String? { sharedDefaults?.string(forKey: authorizationEpochKey) }

    public static func invalidateAuthorization() {
        sharedDefaults?.set(UUID().uuidString, forKey: authorizationEpochKey)
        notifyAuthorizationChanged()
    }

    public static var authorizationDeadline: Date? {
        sharedDefaults?.object(forKey: authorizationDeadlineKey) as? Date
    }

    public static func setAuthorizationDeadline(_ deadline: Date?) {
        let defaults = sharedDefaults
        guard (defaults?.object(forKey: authorizationDeadlineKey) as? Date) != deadline else { return }
        defaults?.set(deadline, forKey: authorizationDeadlineKey)
        notifyAuthorizationChanged()
    }

    private static func notifyAuthorizationChanged() {
        CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(), sharedAuthorizationNotification, nil, nil, true)
    }

    public static var isSharedAppLockEnabled: Bool { sharedDefaults?.bool(forKey: WidgetSnapshotStore.sharedLockKey) == true }

    public static func sharedDirectory() throws -> URL {
        guard let url = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: groupID) else {
            throw SystemEntryError.unavailable
        }
        return url.appendingPathComponent("SystemEntries", isDirectory: true)
    }
}

public struct ShareAuthorizationGrant: Sendable {
    private let epoch: String?
    private let startedAt: Date
    public private(set) var expiresAt: Date?

    public init(epoch: String?, startedAt: Date) {
        self.epoch = epoch
        self.startedAt = startedAt
    }

    public mutating func isCurrent(epoch: String?, deadline: Date?, now: Date = Date()) -> Bool {
        guard self.epoch == epoch, now >= startedAt else { return false }
        if let deadline, deadline >= startedAt {
            expiresAt = min(expiresAt ?? deadline, deadline)
        }
        return expiresAt.map { now < $0 } ?? true
    }
}

/// Only this manifest goes into the shared file container. Endpoints, headers and keys
/// are kept together in the shared Keychain, so even URL query credentials stay off disk.
public struct SharedModelEntry: Codable, Hashable, Identifiable, Sendable {
    public var target: ResolvedModelTarget
    public var spec: ModelSpec
    public var connectionID: UUID
    public var id: String { target.id }

    public init(target: ResolvedModelTarget, spec: ModelSpec, connectionID: UUID) {
        self.target = target
        self.spec = spec
        self.connectionID = connectionID
    }
}

public struct SharedConnection: Codable, Equatable, Sendable {
    public var baseURL: String
    public var apiKey: String
    public var extraAPIKeys: [String]? = nil
    public var idleTimeoutSeconds: Int? = nil
    public var headers: [CustomHeader]

    public init(
        baseURL: String,
        apiKey: String,
        extraAPIKeys: [String]? = nil,
        idleTimeoutSeconds: Int? = nil,
        headers: [CustomHeader]
    ) {
        self.baseURL = baseURL
        self.apiKey = apiKey
        self.extraAPIKeys = extraAPIKeys
        self.idleTimeoutSeconds = idleTimeoutSeconds
        self.headers = headers
    }

    public var allAPIKeys: [String] {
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

    public func request(
        for entry: SharedModelEntry,
        text: String,
        systemPrompt: String,
        attachments: [MessageAttachment] = []
    ) throws -> LLMChatRequest {
        guard !allAPIKeys.isEmpty || headers.contains(where: {
            $0.isEnabled && CustomHeader.looksSensitive($0.key) && !$0.value.isEmpty
        }) || NetworkLocation.isLocalOrPrivate(baseURL: baseURL) else {
            throw LLMError.missingAPIKey(entry.target.providerName)
        }
        let customTimeout = idleTimeoutSeconds.flatMap { $0 > 0 ? TimeInterval($0) : nil }
        return LLMChatRequest(
            providerName: entry.target.providerName,
            protocolType: entry.target.protocolType,
            baseURL: baseURL,
            apiKey: apiKey,
            apiKeys: extraAPIKeys ?? [],
            customHeaders: headers,
            modelID: entry.target.modelID,
            supportsReasoning: entry.spec.supportsReasoning,
            systemPrompt: systemPrompt,
            messages: [.init(role: .user, content: text, attachments: attachments)],
            temperature: nil,
            topP: 1,
            maxOutputTokens: nil,
            enableThinking: false,
            thinkingBudgetTokens: 0,
            idleTimeoutSeconds: customTimeout
        )
    }
}

public struct SharedConnectionKeychain: Sendable {
    public var groupID: String
    private let service = "com.iosbox.system-entry-connections"

    public init(groupID: String = SystemEntryLocation.groupID) {
        self.groupID = groupID
    }

    private var baseQuery: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service, kSecAttrAccessGroup as String: groupID]
    }

    private func query(_ id: UUID) -> [String: Any] {
        var q = baseQuery
        q[kSecAttrAccount as String] = id.uuidString
        return q
    }

    public func save(_ connection: SharedConnection, id: UUID) throws {
        let encoded = try JSONEncoder().encode(connection)
        let secretAttributes: [String: Any] = [
            kSecValueData as String: encoded,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        ]
        let matchQuery = query(id)
        var addQuery = matchQuery
        for (key, value) in secretAttributes { addQuery[key] = value }
        var status = SecItemAdd(addQuery as CFDictionary, nil)
        if status == errSecDuplicateItem {
            status = SecItemUpdate(matchQuery as CFDictionary, secretAttributes as CFDictionary)
        }
        guard status == errSecSuccess else { throw SystemEntryError.credentials(status) }
    }

    public func load(id: UUID) throws -> SharedConnection {
        var q = query(id)
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var value: AnyObject?
        let status = SecItemCopyMatching(q as CFDictionary, &value)
        guard status == errSecSuccess, let data = value as? Data else { throw SystemEntryError.credentials(status) }
        return try JSONDecoder().decode(SharedConnection.self, from: data)
    }

    public func delete(id: UUID) { SecItemDelete(query(id) as CFDictionary) }

    public func sweep(retaining activeIDs: Set<UUID>) {
        var q = baseQuery
        q[kSecReturnAttributes as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitAll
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
public struct SharedDraftEntry: Codable, Sendable {
    public var id = UUID()
    public var createdAt = Date()
    public let title: String
    public let text: String
    public let attachments: [MessageAttachment]
    fileprivate var blobGeneration: UUID?

    public init(input: ReadingInput, link: String, question: String) throws {
        let linkOnly = input.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && input.attachments.isEmpty
        let cleanLink = linkOnly ? Self.sanitizeLinkOnlyDraft(link) : Self.sanitizeSharedLink(link)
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

    private static func sanitizeLinkOnlyDraft(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.utf8.count <= 4_096,
              var parts = URLComponents(string: trimmed),
              let url = parts.url, (try? URLReader.validate(url)) != nil else {
            return sanitizeSharedLink(raw)
        }
        // A query can contain credentials or identify an entirely different article.
        // Do not turn a parameterized link into an apparently equivalent, fetchable URL.
        let hadQuery = parts.percentEncodedQuery != nil
        parts.query = nil
        parts.fragment = nil
        guard let safe = parts.url?.absoluteString else { return "" }
        if hadQuery {
            return String(localized: "网页来源（已省略参数）：\(safe)。要准确读取，请从 Safari 分享正文或 PDF，或手动粘贴确认后的完整网址。")
        }
        return safe
    }

    public static func sanitizeSharedLink(_ raw: String) -> String {
        ReadingInput.sharedSourceURL(raw)?.absoluteString ?? ""
    }
}

public struct SystemEntryStore: Sendable {
    public let directory: URL
    public init(directory: URL) { self.directory = directory }
    public init() throws { directory = try SystemEntryLocation.sharedDirectory() }

    public func models() throws -> [SharedModelEntry] {
        let url = directory.appendingPathComponent("models.json")
        guard FileManager.default.fileExists(atPath: url.path) else { return [] }
        return try JSONDecoder().decode([SharedModelEntry].self, from: boundedData(url, limit: 2_000_000))
    }

    public func saveModels(_ models: [SharedModelEntry]) throws {
        let encoder = JSONEncoder()
        var budget = 2_000_000 - 2
        var fitting: [SharedModelEntry] = []
        for model in models {
            let size = try encoder.encode(model).count + (fitting.isEmpty ? 0 : 1)
            guard size <= budget else { continue }
            budget -= size
            fitting.append(model)
        }
        try write(encoder.encode(fitting), to: directory.appendingPathComponent("models.json"))
    }

    private static let sidecarPrefix = "__SIDECAR__:"
    public static let stagedFilePrefix = "__STAGED_FILE__:"
    private var draftInbox: URL { directory.appendingPathComponent("PendingDrafts", isDirectory: true) }
    private var resultsDirectory: URL { directory.appendingPathComponent("Results", isDirectory: true) }

    private func withAdvisoryLock<T>(_ body: () throws -> T) throws -> T {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let lockURL = directory.appendingPathComponent(".entries.lock")
        let fd = open(lockURL.path, O_CREAT | O_RDWR | O_CLOEXEC, S_IRUSR | S_IWUSR)
        guard fd >= 0 else { throw SystemEntryError.storage }
        defer { close(fd) }
        while flock(fd, LOCK_EX) != 0 {
            guard errno == EINTR else { throw SystemEntryError.storage }
        }
        return try body()
    }

    private func sidecarURL(draftID: UUID, attachmentID: UUID, generation: UUID?) -> URL {
        let suffix = generation.map { "-" + $0.uuidString } ?? ""
        return draftInbox.appendingPathComponent("\(draftID.uuidString)-\(attachmentID.uuidString)\(suffix).blob")
    }

    private func receiptSidecarURL(receiptID: UUID, attachmentID: UUID, generation: UUID?) -> URL {
        let suffix = generation.map { "-" + $0.uuidString } ?? ""
        return resultsDirectory.appendingPathComponent("\(receiptID.uuidString)-\(attachmentID.uuidString)\(suffix).blob")
    }

    public func removeDraftFiles(for draftFile: URL) {
        _ = try? withAdvisoryLock {
            let stem = draftFile.deletingPathExtension().lastPathComponent
            try? FileManager.default.removeItem(at: draftFile)
            guard let all = try? FileManager.default.contentsOfDirectory(at: draftInbox, includingPropertiesForKeys: nil) else { return }
            for candidate in all where candidate.pathExtension == "blob" && candidate.lastPathComponent.hasPrefix(stem + "-") {
                try? FileManager.default.removeItem(at: candidate)
            }
        }
    }

    public func saveDraft(_ draft: SharedDraftEntry) throws {
        try withAdvisoryLock {
            let fm = FileManager.default
            try fm.createDirectory(at: draftInbox, withIntermediateDirectories: true)
            markDirectoryExcludedFromBackup()
            var slimAttachments: [MessageAttachment] = []
            var writtenSidecars: [URL] = []
            var stagedFilesToCleanup: [URL] = []
            let draftFile = draftInbox.appendingPathComponent(draft.id.uuidString + ".json")
            let previous = try fm.contentsOfDirectory(at: draftInbox, includingPropertiesForKeys: nil).filter {
                $0.pathExtension == "blob" && $0.lastPathComponent.hasPrefix(draft.id.uuidString + "-")
            }
            // Keep the currently published manifest and its blobs intact until the
            // replacement JSON is atomically committed. First saves retain legacy names.
            let generation = previous.isEmpty ? nil : UUID()
            guard Set(draft.attachments.map(\.id)).count == draft.attachments.count else { throw SystemEntryError.storage }
            do {
                for var att in draft.attachments {
                    if let marker = att.dataBase64, marker.hasPrefix(Self.stagedFilePrefix) {
                        let path = String(marker.dropFirst(Self.stagedFilePrefix.count))
                        let stagedURL = URL(fileURLWithPath: path)
                        guard fm.fileExists(atPath: stagedURL.path),
                              let size = try? stagedURL.resourceValues(forKeys: [.fileSizeKey]).fileSize,
                              size >= 0, size <= ShareLimits.maximumSharedPDFBytes else {
                            throw SystemEntryError.storage
                        }
                        let blobURL = sidecarURL(draftID: draft.id, attachmentID: att.id, generation: generation)
                        try fm.copyItem(at: stagedURL, to: blobURL)
                        stagedFilesToCleanup.append(stagedURL)
                        try? fm.setAttributes([.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication], ofItemAtPath: blobURL.path)
                        writtenSidecars.append(blobURL)
                        att.dataBase64 = "\(Self.sidecarPrefix)\(att.id.uuidString)"
                    } else if let b64 = att.dataBase64, b64.utf8.count > 512 * 1024,
                              let rawBytes = autoreleasepool(invoking: { Data(base64Encoded: b64) }) {
                        guard rawBytes.count <= ShareLimits.maximumSharedPDFBytes else { throw SystemEntryError.storage }
                        let blobURL = sidecarURL(draftID: draft.id, attachmentID: att.id, generation: generation)
                        try write(rawBytes, to: blobURL)
                        writtenSidecars.append(blobURL)
                        att.dataBase64 = "\(Self.sidecarPrefix)\(att.id.uuidString)"
                    }
                    slimAttachments.append(att)
                }
                var slimDraft = SharedDraftEntry(
                    id: draft.id, createdAt: draft.createdAt, title: draft.title,
                    text: draft.text, attachments: slimAttachments
                )
                let encoder = JSONEncoder()
                encoder.outputFormatting = [.withoutEscapingSlashes]
                slimDraft.blobGeneration = generation
                let data = try encoder.encode(slimDraft)
                guard data.count <= 32 * 1024 * 1024 else { throw SystemEntryError.storage }
                try write(data, to: draftFile)
                previous.forEach { try? fm.removeItem(at: $0) }
                stagedFilesToCleanup.forEach { try? fm.removeItem(at: $0) }
            } catch {
                writtenSidecars.forEach { try? fm.removeItem(at: $0) }
                throw error
            }
        }
    }

    public func draftFiles() throws -> [URL] {
        try jsonFiles(in: draftInbox)
    }

    public func sweepOrphanedDraftBlobs(now: Date = Date(), minimumAge: TimeInterval = 180) {
        _ = try? withAdvisoryLock {
            for folder in [draftInbox, resultsDirectory] {
                guard let all = try? FileManager.default.contentsOfDirectory(
                    at: folder,
                    includingPropertiesForKeys: [.contentModificationDateKey]
                ) else { continue }
                let activeStems = all.compactMap { $0.pathExtension == "json" ? $0.deletingPathExtension().lastPathComponent : nil }
                let uuidStems = Set(activeStems.filter { $0.count == 36 })
                let otherPrefixes = activeStems.filter { $0.count != 36 }.map { $0 + "-" }
                for candidate in all where candidate.pathExtension == "blob" {
                    let name = candidate.deletingPathExtension().lastPathComponent
                    let hasUUIDParent = name.count > 36 && name[name.index(name.startIndex, offsetBy: 36)] == "-"
                        && uuidStems.contains(String(name.prefix(36)))
                    guard !hasUUIDParent && !otherPrefixes.contains(where: { name.hasPrefix($0) }) else { continue }
                    let modified = (try? candidate.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                    if now.timeIntervalSince(modified) > minimumAge {
                        try? FileManager.default.removeItem(at: candidate)
                    }
                }
            }
        }
    }

    public func readDraft(_ file: URL) throws -> SharedDraftEntry {
        try withAdvisoryLock {
            let entry = try JSONDecoder().decode(SharedDraftEntry.self, from: boundedData(file, limit: 32 * 1024 * 1024))
            guard file.deletingPathExtension().lastPathComponent == entry.id.uuidString else { throw SystemEntryError.importFailed }
            var hydrated: [MessageAttachment] = []
            for var att in entry.attachments {
                if let marker = att.dataBase64, marker.hasPrefix(Self.sidecarPrefix) {
                    let rawID = String(marker.dropFirst(Self.sidecarPrefix.count))
                    guard let attID = UUID(uuidString: rawID), attID == att.id else { throw SystemEntryError.importFailed }
                    let blobURL = sidecarURL(draftID: entry.id, attachmentID: attID, generation: entry.blobGeneration)
                    let bytes = try boundedData(blobURL, limit: ShareLimits.maximumSharedPDFBytes)
                    att.dataBase64 = autoreleasepool { bytes.base64EncodedString() }
                }
                hydrated.append(att)
            }
            return SharedDraftEntry(
                id: entry.id, createdAt: entry.createdAt, title: entry.title, text: entry.text, attachments: hydrated
            )
        }
    }

    public static let maximumReceiptBytes = 12_000_000

    public func save(_ receipt: ExternalRunReceipt) throws {
        try withAdvisoryLock {
            let fm = FileManager.default
            try fm.createDirectory(at: resultsDirectory, withIntermediateDirectories: true)
            markDirectoryExcludedFromBackup()
            var slim = receipt
            let attachments = receipt.attachments ?? []
            guard Set(attachments.map(\.id)).count == attachments.count else { throw SystemEntryError.storage }
            let previous = try fm.contentsOfDirectory(at: resultsDirectory, includingPropertiesForKeys: nil).filter {
                $0.pathExtension == "blob" && $0.lastPathComponent.hasPrefix(receipt.id.uuidString + "-")
            }
            let generation = previous.isEmpty ? nil : UUID()
            var staged = [URL]()
            do {
                for (index, att) in attachments.enumerated() {
                    guard let b64 = att.dataBase64 else { continue }
                    guard !b64.hasPrefix(Self.sidecarPrefix) else { throw SystemEntryError.storage }
                    guard b64.utf8.count > 64 * 1024 else { continue }
                    guard let bytes = autoreleasepool(invoking: { Data(base64Encoded: b64) }),
                          bytes.count <= ShareLimits.maximumSharedPDFBytes else { throw SystemEntryError.storage }
                    let blob = receiptSidecarURL(receiptID: receipt.id, attachmentID: att.id, generation: generation)
                    try write(bytes, to: blob)
                    staged.append(blob)
                    let suffix = generation.map { ":" + $0.uuidString } ?? ""
                    slim.attachments?[index].dataBase64 = Self.sidecarPrefix + att.id.uuidString + suffix
                }
                let data = try JSONEncoder().encode(slim)
                guard data.count <= Self.maximumReceiptBytes else { throw SystemEntryError.storage }
                try write(data, to: resultsDirectory.appendingPathComponent(receipt.id.uuidString + ".json"))
            } catch {
                for url in staged { try? fm.removeItem(at: url) }
                throw error
            }
            for url in previous { try? fm.removeItem(at: url) }
        }
    }

    public func receiptFiles() throws -> [URL] {
        try jsonFiles(in: resultsDirectory).sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    private func jsonFiles(in folder: URL) throws -> [URL] {
        guard FileManager.default.fileExists(atPath: folder.path) else { return [] }
        return try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "json" }
    }

    public func readReceipt(_ url: URL, now: Date = Date()) throws -> ExternalRunReceipt? {
        try withAdvisoryLock {
            // Earlier writers did not cap the serialized envelope. Recover one such receipt at a time.
            let data = try boundedData(url, limit: 2 * Self.maximumReceiptBytes)
            var receipt = try JSONDecoder().decode(ExternalRunReceipt.self, from: data)
            if receipt.isRunning {
                guard now.timeIntervalSince(receipt.updatedAt) > 180 else { return nil }
                receipt.isRunning = false
                receipt.error = String(localized: "分享处理被系统中断，已保留收到的内容。")
                if let last = receipt.records.indices.last { receipt.records[last].statusRaw = RequestStatus.interrupted.rawValue }
            }
            if let attachments = receipt.attachments, !attachments.isEmpty {
                var hydrated: [MessageAttachment] = []
                for var att in attachments {
                    if let marker = att.dataBase64, marker.hasPrefix(Self.sidecarPrefix) {
                        let parts = marker.dropFirst(Self.sidecarPrefix.count).split(separator: ":", omittingEmptySubsequences: false)
                        let generation = parts.count == 2 ? UUID(uuidString: String(parts[1])) : nil
                        guard parts.count == 1 || generation != nil,
                              UUID(uuidString: String(parts[0])) == att.id else { throw SystemEntryError.importFailed }
                        let blobURL = receiptSidecarURL(receiptID: receipt.id, attachmentID: att.id, generation: generation)
                        let bytes = try boundedData(blobURL, limit: ShareLimits.maximumSharedPDFBytes)
                        att.dataBase64 = autoreleasepool { bytes.base64EncodedString() }
                    }
                    hydrated.append(att)
                }
                receipt.attachments = hydrated
            }
            return receipt
        }
    }

    public func receiptBatch(now: Date = Date()) throws -> (entries: [(URL, ExternalRunReceipt)], failed: [URL]) {
        var entries: [(URL, ExternalRunReceipt)] = []
        var failed: [URL] = []
        for url in try receiptFiles() {
            do {
                if let receipt = try readReceipt(url, now: now) { entries.append((url, receipt)) }
            } catch { failed.append(url) }
        }
        return (entries, failed)
    }

    public func receipts(now: Date = Date()) throws -> [(URL, ExternalRunReceipt)] {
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

    private func markDirectoryExcludedFromBackup() {
        var dir = directory
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? dir.setResourceValues(values)
    }

    private func write(_ data: Data, to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        markDirectoryExcludedFromBackup()
        try data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }
}
