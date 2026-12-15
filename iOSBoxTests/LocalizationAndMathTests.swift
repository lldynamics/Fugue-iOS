import XCTest
@testable import iOSBox
import FugueCore

/// Multi-language localization (zh-Hans, zh-Hant, en, en-US, ja) and SwiftMath rendering.
final class LocalizationTests: XCTestCase {

    private let expectedLanguages = ["en", "en-US", "zh-Hans", "zh-Hant", "ja"]

    private func bundle(for lang: String) throws -> Bundle {
        let path = try XCTUnwrap(Bundle.main.path(forResource: lang, ofType: "lproj"), "app must ship \(lang).lproj")
        return try XCTUnwrap(Bundle(path: path))
    }

    private func localized(_ key: String, lang: String) throws -> String {
        try bundle(for: lang).localizedString(forKey: key, value: "⚠️MISSING", table: nil)
    }

    private func english(_ key: String) throws -> String {
        try localized(key, lang: "en")
    }

    func testAppShipsEnglishAndChineseLocalizations() throws {
        for lang in expectedLanguages {
            XCTAssertTrue(Bundle.main.localizations.contains(lang), "Bundle.main.localizations missing \(lang)")
        }
        XCTAssertEqual(Bundle.main.developmentLocalization, "en", "languages other than shipped locales fall back to English")

        // Chinese must have its own table; otherwise iOS falls back to the English one.
        XCTAssertEqual(try localized("新对话", lang: "zh-Hans"), "新对话")
        XCTAssertEqual(try localized("停止生成", lang: "zh-Hans"), "停止生成")
        XCTAssertEqual(try localized("新对话", lang: "zh-Hant"), "新對話")
        XCTAssertEqual(try localized("停止生成", lang: "zh-Hant"), "停止生成")
        XCTAssertEqual(try localized("新对话", lang: "ja"), "新規チャット")
        XCTAssertEqual(try localized("停止生成", lang: "ja"), "生成を停止")
        XCTAssertEqual(try localized("新对话", lang: "en-US"), "New Chat")
        XCTAssertEqual(try localized("已取消", lang: "en-US"), "Canceled")
    }

    func testRepresentativeStringsAreTranslated() throws {
        XCTAssertEqual(try english("夜奔"), "Fugue")
        XCTAssertEqual(try english("新对话"), "New Chat")
        XCTAssertEqual(try english("服务商"), "Providers")
        XCTAssertEqual(try english("好友"), "Friends")
        XCTAssertEqual(try english("停止生成"), "Stop Generating")
        XCTAssertEqual(try english("OpenAI 兼容协议"), "OpenAI-Compatible")
        XCTAssertEqual(try english("语习私教"), "English Coach")
        XCTAssertEqual(try english("圆桌沙龙"), "Roundtable Salon")

        // Verify previously hardcoded Chinese strings now resolve in all languages.
        XCTAssertEqual(try english("在本机运行"), "Run On-Device")
        XCTAssertEqual(try localized("在本机运行", lang: "en-US"), "Run On-Device")
        XCTAssertEqual(try localized("在本机运行", lang: "zh-Hant"), "在本機執行")
        XCTAssertEqual(try localized("在本机运行", lang: "ja"), "デバイス上で実行")

        XCTAssertEqual(try english("语义模型已就绪"), "Semantic model is ready.")
        XCTAssertEqual(try english("代码片段。"), "Code block.")
        XCTAssertEqual(try localized("代码片段。", lang: "ja"), "コードブロック。")
        XCTAssertEqual(try localized("夜奔", lang: "zh-Hant"), "夜奔")
        XCTAssertEqual(try localized("夜奔", lang: "ja"), "Fugue")
        XCTAssertEqual(try localized("服务商", lang: "ja"), "プロバイダー")
    }

    func testFormatStringsKeepTheirPlaceholders() throws {
        XCTAssertEqual(String(format: try english("最近 %lld 条"), 20), "Last 20")
        XCTAssertEqual(String(format: try english("模型列表（已启用 %lld/%lld）"), 3, 10), "Models (3/10 enabled)")
        XCTAssertEqual(String(format: try english("请先在「设置」页面为「%@」配置 API Key（本地服务若免鉴权可忽略）"), "DeepSeek"),
                       "Add an API key for “DeepSeek” in Settings first (not needed for local services without authentication).")

        XCTAssertEqual(String(format: try localized("最近 %lld 条", lang: "zh-Hant"), 20), "最近 20 則")
        XCTAssertEqual(String(format: try localized("最近 %lld 条", lang: "ja"), 20), "直近 20 件")
        XCTAssertEqual(String(format: try localized("实时语音 · %@", lang: "en-US"), "gpt-realtime"), "Live Voice · gpt-realtime")
        XCTAssertEqual(String(format: try localized("扫描文档-OCR-%lld页.txt", lang: "en"), 3), "Scanned-Document-OCR-3p.txt")
    }

    func testEnglishInfoPlistPermissionStrings() throws {
        let expectedDisplayNames: [String: String] = [
            "en": "Fugue",
            "en-US": "Fugue",
            "ja": "Fugue",
            "zh-Hans": "夜奔",
            "zh-Hant": "夜奔"
        ]
        let requiredKeys = [
            "CFBundleDisplayName",
            "CFBundleName",
            "NSCameraUsageDescription",
            "NSFaceIDUsageDescription",
            "NSLocalNetworkUsageDescription",
            "NSMicrophoneUsageDescription",
            "NSPhotoLibraryUsageDescription",
            "NSSpeechRecognitionUsageDescription"
        ]
        let chinese = try NSRegularExpression(pattern: "[\\u4e00-\\u9fff]")

        for lang in expectedLanguages {
            let langBundle = try bundle(for: lang)
            let path = try XCTUnwrap(langBundle.path(forResource: "InfoPlist", ofType: "strings"), "\(lang) missing InfoPlist.strings")
            let strings = try XCTUnwrap(NSDictionary(contentsOfFile: path) as? [String: String])
            XCTAssertEqual(strings["CFBundleDisplayName"], expectedDisplayNames[lang], "Display name mismatch for \(lang)")
            for key in requiredKeys {
                let value = try XCTUnwrap(strings[key], "\(lang) InfoPlist missing \(key)")
                XCTAssertFalse(value.isEmpty, "\(lang) InfoPlist empty \(key)")
                if lang == "en" || lang == "en-US" {
                    let match = chinese.firstMatch(in: value, range: NSRange(value.startIndex..., in: value))
                    XCTAssertNil(match, "\(lang) InfoPlist[\(key)] contains Chinese: \(value)")
                }
            }
        }
        let enPath = try XCTUnwrap(try bundle(for: "en").path(forResource: "InfoPlist", ofType: "strings"))
        let enStrings = try XCTUnwrap(NSDictionary(contentsOfFile: enPath) as? [String: String])
        XCTAssertEqual(enStrings["NSCameraUsageDescription"], "Used to take photos and send them to AI models for analysis.")
    }

    /// The compiled tables must cover the catalog across all shipped languages and contain no
    /// leftover Chinese text in English or Simplified-only leakage in Traditional Chinese / Japanese.
    func testCompiledEnglishTableIsCompleteAndChineseFree() throws {
        let chinese = try NSRegularExpression(pattern: "[\\u4e00-\\u9fff]")
        let scOnlyForHant = CharacterSet(charactersIn: "这们为说请选设链络页读写记录译语话对问题发删编辑显隐关闭开继续错误检导备账号码权网传输缓图视频风书签预览标仅将还无")

        for lang in expectedLanguages {
            let langBundle = try bundle(for: lang)
            let path = try XCTUnwrap(langBundle.path(forResource: "Localizable", ofType: "strings"), "\(lang) missing Localizable.strings")
            let table = try XCTUnwrap(NSDictionary(contentsOfFile: path) as? [String: String])
            XCTAssertGreaterThan(table.count, 2500, "\(lang) Localizable.strings count unexpectedly low: \(table.count)")

            if lang == "en" || lang == "en-US" {
                let leftovers = table.filter { _, value in
                    chinese.firstMatch(in: value, range: NSRange(value.startIndex..., in: value)) != nil
                }
                XCTAssertEqual(leftovers.keys.sorted(), [], "\(lang) values containing Chinese")
            } else if lang == "zh-Hant" {
                let scLeaks = table.filter { _, value in
                    value.unicodeScalars.contains { scOnlyForHant.contains($0) }
                }
                XCTAssertEqual(scLeaks.keys.sorted(), [], "zh-Hant values containing Simplified-only characters")
            }
        }
    }

    func testFeatureTablesShipTheSameKeysInEveryLanguage() throws {
        let tables = ["ChatGPTConnection", "MCPApproval", "TurnSaveStatus"]
        for table in tables {
            var sourceKeys: Set<String>?
            for lang in ["zh-Hans", "en", "en-US", "zh-Hant", "ja"] {
                let langBundle = try bundle(for: lang)
                let url = try XCTUnwrap(langBundle.url(forResource: table, withExtension: "strings"))
                let data = try Data(contentsOf: url)
                let plist = try PropertyListSerialization.propertyList(from: data, format: nil)
                let strings = try XCTUnwrap(plist as? [String: String])
                XCTAssertFalse(strings.isEmpty)
                XCTAssertTrue(strings.values.allSatisfy { !$0.isEmpty })
                if let sourceKeys {
                    XCTAssertEqual(Set(strings.keys), sourceKeys, "\(table) keys in \(lang)")
                } else {
                    sourceKeys = Set(strings.keys)
                }
            }
        }
    }

    func testEnglishAppShortcutsPhrasesAreTranslatedAndChineseFree() throws {
        let chinese = try NSRegularExpression(pattern: "[\\u4e00-\\u9fff]")
        for lang in expectedLanguages {
            let langBundle = try bundle(for: lang)
            let path = try XCTUnwrap(langBundle.path(forResource: "AppShortcuts", ofType: "strings"), "\(lang) missing AppShortcuts.strings")
            let table = try XCTUnwrap(NSDictionary(contentsOfFile: path) as? [String: String])
            let minCount = (lang == "en" || lang == "en-US" || lang == "ja") ? 14 : 7
            XCTAssertGreaterThanOrEqual(table.count, minCount, "\(lang) AppShortcuts.strings count too small")

            for (key, phrase) in table {
                XCTAssertTrue(phrase.contains("${applicationName}"), "[\(lang)] Shortcut phrase missing applicationName token: \(key)")
                if lang == "en" || lang == "en-US" {
                    let match = chinese.firstMatch(in: phrase, range: NSRange(phrase.startIndex..., in: phrase))
                    XCTAssertNil(match, "[\(lang)] AppShortcuts phrase still contains Chinese: \(phrase)")
                }
            }
        }
    }

    func testChatReplyLanguageFollowsAppLocalizationAndPreservesSpecificInstructions() {
        let task = "Translate the quoted text into French and retain the identifier getUserID()."
        for identifier in expectedLanguages {
            let language = AppLanguageSettings.displayName(for: identifier)
            let prompt = PromptTemplateEngine.renderChatSystemPrompt(task, target: nil, replyLanguage: language)
            XCTAssertTrue(prompt.contains("By default, reply in \(language),"))
            XCTAssertTrue(prompt.contains("Follow any specific language or translation request"))
            XCTAssertTrue(prompt.contains("terms whose translation would be ambiguous in their original form"))
            XCTAssertTrue(prompt.hasSuffix(task))
        }
        let defaultPrompt = PromptTemplateEngine.renderChatSystemPrompt("", target: nil)
        XCTAssertTrue(defaultPrompt.contains("By default, reply in \(AppLanguageSettings.currentDisplayName()),"))
    }

    func testAppLanguageSettingsShortcutAndDisplayNames() throws {
        XCTAssertNotNil(AppLanguageSettings.systemSettingsURL)
        XCTAssertEqual(AppLanguageSettings.displayName(for: "zh-Hans"), "简体中文")
        XCTAssertEqual(AppLanguageSettings.displayName(for: "zh-Hant"), "繁體中文")
        XCTAssertEqual(AppLanguageSettings.displayName(for: "en"), "English")
        XCTAssertEqual(AppLanguageSettings.displayName(for: "en-US"), "English (US)")
        XCTAssertEqual(AppLanguageSettings.displayName(for: "en_US"), "English (US)")
        XCTAssertEqual(AppLanguageSettings.displayName(for: "ja"), "日本語")
        XCTAssertFalse(AppLanguageSettings.currentDisplayName().isEmpty)

        XCTAssertEqual(try english("应用语言"), "App Language")
        XCTAssertEqual(try localized("应用语言", lang: "en-US"), "App Language")
        XCTAssertEqual(try localized("应用语言", lang: "zh-Hant"), "應用語言")
        XCTAssertEqual(try localized("应用语言", lang: "ja"), "アプリの言語")
    }
}

@MainActor
final class MathRenderingTests: XCTestCase {

    func testValidLaTeXRendersAndInvalidReturnsNil() throws {
        let inline = try XCTUnwrap(MathRenderer.render(latex: "E = mc^2", fontSize: 17, colorScheme: .light, displayStyle: false))
        XCTAssertGreaterThan(inline.image.size.width, 0)
        XCTAssertGreaterThanOrEqual(inline.descent, 0)

        let fraction = try XCTUnwrap(MathRenderer.render(latex: "\\frac{1}{3}", fontSize: 17, colorScheme: .dark, displayStyle: true))
        XCTAssertGreaterThan(fraction.descent, 0, "a fraction extends below the baseline")

        XCTAssertNil(MathRenderer.render(latex: "\\frac{1}{2", fontSize: 17, colorScheme: .light, displayStyle: true))
        XCTAssertNil(MathRenderer.render(latex: "   ", fontSize: 17, colorScheme: .light, displayStyle: true))
    }

    func testInlineMathSplitting() {
        XCTAssertEqual(InlineMathParser.split("质能方程 $E=mc^2$ 成立"), [.text("质能方程 "), .math("E=mc^2", display: false), .text(" 成立")])
        XCTAssertEqual(InlineMathParser.split(#"而 \(\alpha\) 是"#), [.text("而 "), .math(#"\alpha"#, display: false), .text(" 是")])
        XCTAssertEqual(InlineMathParser.split("公式 $$x^2$$ 行内"), [.text("公式 "), .math("x^2", display: true), .text(" 行内")])
    }

    func testCurrencyCodeAndEscapesStayText() {
        for text in ["价格是 $5 和 $10。", "costs $3.50 per $1M", "`echo $HOME$`", #"转义 \$x\$ 不是公式"#, "$ x$"] {
            let segments = InlineMathParser.split(text)
            XCTAssertFalse(segments.contains { if case .math = $0 { return true } else { return false } }, text)
        }
    }
}
