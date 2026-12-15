import Foundation

public enum BookImportError: LocalizedError, Sendable {
    case fileType, fileLimit, textLimit, invalidBook, noText, locked, name, aliases, noMatches, unavailable, cannotSave

    public var errorDescription: String? {
        switch self {
        case .fileType: return String(localized: "请选择 EPUB、TXT、Markdown、DOCX、XLSX、PPTX 或带文字的 PDF 文件。")
        case .fileLimit: return String(localized: "书籍文件最大为 64 MB。")
        case .textLimit: return String(localized: "本卷正文过长，请将书籍分卷后导入。")
        case .invalidBook: return String(localized: "无法读取这本书的目录或正文。")
        case .noText: return String(localized: "没有找到可读正文。扫描版 PDF 可以先做文字识别。")
        case .locked: return String(localized: "这本书的正文受保护，请选择可以直接读取文字的文件。")
        case .name: return String(localized: "请填写书中的人物姓名，最多 60 个字符。")
        case .aliases: return String(localized: "最多填写 8 个别名，每个不超过 60 个字符。")
        case .noMatches: return String(localized: "所选章节中没找到这个人物。请核对书里的名字、补充别名或调整阅读进度。")
        case .unavailable: return String(localized: "找不到这本书，请到「书中好友」重新导入同一版本。")
        case .cannotSave: return String(localized: "当前数据库无法保存书籍或好友。")
        }
    }
}
