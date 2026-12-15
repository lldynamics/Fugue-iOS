import Foundation
import FugueCore

struct GroupPersona: Codable, Equatable, Sendable {
    var materials: [PersonaMaterial] = []
    var feeds: [PersonaFeed] = []
    var isEmpty: Bool { materials.isEmpty && feeds.isEmpty }
}

struct PersonaMaterial: Codable, Equatable, Identifiable, Sendable {
    static let maximumCount = 6
    static let maximumCharacters = 4_000
    var id = UUID()
    var title: String
    var text: String
    var url: URL?
    /// A public backup omitted the URL; preserve a matching local value on merge.
    var urlRedacted: Bool? = nil
}

/// Read-only source addresses from older profiles and rooms. Old clients must decode these as disabled.
struct PersonaFeed: Codable, Equatable, Identifiable, Sendable {
    enum Kind: String, Codable { case blog, x }

    let id: UUID
    let kind: Kind
    let address: String

    init(id: UUID = UUID(), kind: Kind, address: String) {
        self.id = id
        self.kind = kind
        self.address = address
    }

    private enum CodingKeys: String, CodingKey { case id, kind, address, enabled }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        id = try values.decode(UUID.self, forKey: .id)
        kind = try values.decode(Kind.self, forKey: .kind)
        address = try values.decode(String.self, forKey: .address)
    }

    func encode(to encoder: Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(id, forKey: .id)
        try values.encode(kind, forKey: .kind)
        try values.encode(address, forKey: .address)
        try values.encode(false, forKey: .enabled)
    }

    var displayName: String { kind == .x ? "@" + address : address }
}

// A source notice is part of the local group timeline. Its URL and publisher travel with the message.
struct GroupSourceNotice: Codable, Equatable, Sendable {
    var memberName: String
    var title: String
    var url: URL
    var published: Date?
    var excerpt: String? = nil
    var publicTitle: String {
        // Older feed entries used the first 350 characters of the private URL as their title.
        title == String(url.absoluteString.prefix(350)) ? (url.host ?? "") : title
    }
    var excerptBody: String { [publicTitle, excerpt].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: "\n") }
    var byline: String { String(localized: "\(memberName) · 订阅动态") }
    var body: String { [title, excerpt, url.absoluteString].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: "\n") }
}

enum PersonaError: LocalizedError {
    case empty, noSpeaker, noMatches, tooLarge, invalidFeed
    var errorDescription: String? {
        switch self {
        case .empty: return String(localized: "没有可导入的文字。")
        case .noSpeaker: return String(localized: "请输入记录中这位发言人的名字。")
        case .noMatches: return String(localized: "没有找到此人的发言。请核对名字和聊天记录格式。")
        case .tooLarge: return String(localized: "请选择不超过 2 MB 的文本文件。")
        case .invalidFeed: return String(localized: "未找到可读取的 RSS 或 Atom 订阅，请填写博客公布的订阅地址。")
        }
    }
}

extension GroupMember {
    /// Preserve local source addresses deliberately omitted from a public backup.
    func preservingRedactedFeedAddresses(from existing: GroupMember?) -> Self {
        guard var persona, let existing = existing?.persona else { return self }
        for index in persona.materials.indices where persona.materials[index].urlRedacted == true && persona.materials[index].url == nil {
            if let original = existing.materials.first(where: { $0.id == persona.materials[index].id }) {
                persona.materials[index].url = original.url
                persona.materials[index].urlRedacted = original.urlRedacted
            }
        }
        for index in persona.feeds.indices where persona.feeds[index].address.isEmpty {
            let source = persona.feeds[index]
            if let original = existing.feeds.first(where: { $0.id == source.id && $0.kind == source.kind }) {
                persona.feeds[index] = original
            }
        }
        var copy = self
        copy.persona = persona
        return copy
    }
}

extension AssistanceSettings {
    var forPersonaBackup: Self {
        var copy = self
        copy.privatePersona = copy.privatePersona?.portableProfile
        return copy
    }
}
