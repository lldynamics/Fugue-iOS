import Foundation
import FugueExtensionShared

public enum AppCompliance {
    // Only an explicit confirmation at an outgoing action sets this version.
    public static let consentKey = "com.iosbox.aiDataConsentAccepted.v2"
    private static let consentRevisionKey = "com.iosbox.aiDataConsentRevision.v1"
    public static let appleSpeechConsentKey = "com.iosbox.appleSpeechNetworkConsent.v1"
    private static let automaticRecipientConsentKey = "com.iosbox.automaticAIRecipientConsent.v1"
    public nonisolated(unsafe) static let consentDefaults: UserDefaults = {
        let group = WidgetSnapshotStore.groupID
        if FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: group) != nil,
           let shared = UserDefaults(suiteName: group) { return shared }
        return .standard
    }()

    public static var privacyPolicyURL: URL? {
        resolvedPrivacyPolicyURL(from: Bundle.main.object(forInfoDictionaryKey: "IOSBoxPrivacyPolicyURL") as? String)
    }

    public static var supportEmail: String? {
        resolvedSupportEmail(from: Bundle.main.object(forInfoDictionaryKey: "IOSBoxSupportEmail") as? String)
    }

    public static func resolvedPrivacyPolicyURL(from raw: String?) -> URL? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty,
              let url = URL(string: trimmed),
              url.scheme?.lowercased() == "https",
              let host = url.host?.lowercased(),
              !host.isEmpty,
              host != "example.com",
              !host.hasSuffix(".example.com"),
              !host.hasSuffix(".invalid") else {
            return nil
        }
        return url
    }

    public static func resolvedSupportEmail(from raw: String?) -> String? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty,
              !trimmed.contains(where: \.isWhitespace) else {
            return nil
        }
        let parts = trimmed.split(separator: "@", omittingEmptySubsequences: false)
        guard parts.count == 2, !parts[0].isEmpty else { return nil }
        let domain = parts[1].lowercased()
        guard domain.contains("."),
              domain != "example.com",
              !domain.hasSuffix(".example.com"),
              !domain.hasSuffix(".invalid") else {
            return nil
        }
        return trimmed
    }

    public static func hasAcceptedAIDisclosure(defaults: UserDefaults = consentDefaults) -> Bool {
        defaults.bool(forKey: consentKey)
    }

    public static func consentRevision(defaults: UserDefaults = consentDefaults) -> String {
        defaults.string(forKey: consentRevisionKey) ?? ""
    }

    public static func setAcceptedAIDisclosure(_ accepted: Bool, defaults: UserDefaults = consentDefaults) {
        if !accepted { defaults.set(UUID().uuidString, forKey: consentRevisionKey) }
        defaults.set(accepted, forKey: consentKey)
        if !accepted {
            defaults.removeObject(forKey: automaticRecipientConsentKey)
            defaults.removeObject(forKey: appleSpeechConsentKey)
        }
    }

    public static func allowsAppleSpeechNetwork(defaults: UserDefaults = consentDefaults) -> Bool {
        hasAcceptedAIDisclosure(defaults: defaults) && defaults.bool(forKey: appleSpeechConsentKey)
    }

    public static func hasAcceptedAutomaticRecipients(_ scopes: Set<String>, defaults: UserDefaults = consentDefaults) -> Bool {
        scopes.isSubset(of: Set(defaults.stringArray(forKey: automaticRecipientConsentKey) ?? []))
    }

    public static func acceptAutomaticRecipients(_ scopes: Set<String>, defaults: UserDefaults = consentDefaults) {
        guard !scopes.isEmpty else { return }
        let current = Set(defaults.stringArray(forKey: automaticRecipientConsentKey) ?? [])
        defaults.set(current.union(scopes).sorted(), forKey: automaticRecipientConsentKey)
    }

    public static func requireConsent(defaults: UserDefaults = consentDefaults) throws {
        guard hasAcceptedAIDisclosure(defaults: defaults) else { throw ConsentRequired() }
    }

    public struct ConsentRequired: LocalizedError, Sendable {
        public init() {}
        public var errorDescription: String? { String(localized: "请先确认接收方并授权发送。") }
    }

    public struct RequestChanged: LocalizedError, Sendable {
        public init() {}
        public var errorDescription: String? { String(localized: "发送内容或接收方已更改，请重新确认。") }
    }

    /// Endpoints may carry credentials in a path, query or user-info component.
    public static func recipient(provider: String, model: String, baseURL: String) -> String {
        let host = URLComponents(string: baseURL)?.host ?? ""
        return host.isEmpty ? "\(provider) · \(model)" : "\(provider) · \(model) (\(host))"
    }
}
