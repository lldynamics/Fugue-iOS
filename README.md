# 夜奔（Fugue）

原生 **iOS / iPadOS** 多模型聚合与自定义 API（BYOK）AI 对话与阅读工作台（Swift + SwiftUI + SwiftData + Keychain）。中文系统下显示为「夜奔」，英文及其他语言环境下显示为 **Fugue**（Xcode 工程 Target、Bundle ID 与本地存储标识保留 `iOSBox` 以兼容既有数据与钥匙串）。

> 当前阶段聚焦打磨 iOS / iPadOS 原生体验；同时保留开放、版本化的本地数据导出与端到端加密备份/WebDAV 同步格式，为后续跨平台客户端预留完整的数据互通能力（详见 [数据导出与跨平台互通规范](docs/data-interoperability.md)）。

## 从这里开始

- 首次打开可先体验本地示例书摘。书架搜索结果可直接定位原文，选择段落可存为带出处的阅读笔记，或带入一份可编辑的提问草稿。
- 在对话首页或 iPad 边栏点「接着学」设定学习目标。练习中点「记录卡点」，可以留下自己的原话，或点「帮我出一道题」，让模型围绕目标和卡点出题。点「用这道题」后可以修改并保存。再次打开「接着学」，就能回到上次保存的题，接着写未完成的回答。
- 使用自己的 ChatGPT 订阅时，在「连接模型 → OpenAI 官方」点「使用 ChatGPT 继续」。授权后可选择账号支持的模型，订阅凭据仅存于此设备的钥匙串。
- 点「连接模型」验证服务后，可以新增账号或更新指定账号。个人和工作账号可使用相同端点。在对话中搜索已发现的模型，可直接启用并使用。
- Safari 分享的链接和选文、图片及支持的 PDF 可以先存为本地草稿，回到首页再继续编辑。草稿附件支持检查原件、校对识别文字和选择发送内容。
- 在书架点「用一组资料新建对话」，可选择书目和助手，或复用最近讨论过的一组书。资料库也可启用圆桌和英语私教。关闭英语私教后，已有学习日志仍可在「管理可选功能」中查看。
- 并发对比与圆桌在发送前显示请求数或发言上限、已知输入费用和预算提醒。多模型回答可以记录采纳理由、加标签，在资料库回看当时的答案与用量。
- 文字回复下方可直接复制或追问，也可以长按选中文字再追问。「更多」里可以重答、收藏、导出 PDF，或打开「回复详情」查看用量、耗时和输出速度。
- 对话的「分享与导出」可以选择分支或勾选消息，先预览再分享。Markdown 和分页 PDF 默认仅含正文，思考过程、系统提示词及引文可自行勾选。

在会议纪要回复下点「选择会议待办」，勾选事项、调整标题和截止日期，再点「存入提醒事项」。在系统提醒详情中打开链接即可返回该次会议的原文消息。

## 模型工具

- 模型详情的「模型能力实测」可用合成样本测试图片、原生 PDF、工具调用、结构化输出以及官方实时音频握手延迟。切换模型时展开「按任务推荐模型」，可按实测能力、同币种预算或近期响应速度筛选。
- 在「书架 → 书架语义检索」选择书目并搜索。匹配结果可回到原段落。带书籍证据的回答可从更多菜单逐条核对出处。阅读选文可在兼容设备上用系统模型摘要、改写和提取标签。
- 「服务商与设置 → 模型工具」提供资料提取表和本机摘要与改写。资料提取支持逐格校正和 CSV 导出。
- 一对一聊天中，点输入栏麦克风菜单的「实时通话」，选择 OpenAI 官方（Responses API）或 Google Gemini 官方账号及实时音频模型，即可沿用当前分支的近期文字与已启用的记忆进行通话。通话支持直接开口插话或点按轮流发言、蓝牙耳机热切换与双端实时字幕，挂断后自动将转写续入对话树（被打断或未完成的转写可回看，默认排除在后续上下文之外）。
- 在资料库开启并进入「语习私教」，统一涵盖「今日英语」微课与逐词跟读、「自由陪练」（支持 8 种语言情景自选）、「复习与记忆」（跨账号通用的 1/3/7/14/30 天间隔复习池与学情画像）以及「学习日志」。实战室支持「全双工实时通话 ⇄ 回合精练」双模无缝切换，微课与改写点读支持本地音频缓存的云端自然 TTS 与 0.75x 慢速精听，自由陪练不污染主聊天列表并可按需转为普通对话继续深聊。

## 核心特性

1. **四大协议原生支持 + 自由接入 BYOK API**
   - **OpenAI 官方 Responses API & OpenAI 兼容协议**：支持 `/v1/responses` 与 `/v1/chat/completions`，通吃 OpenAI、DeepSeek、OpenRouter、SiliconFlow 硅基流动、OneAPI / NewAPI 中转站、Ollama / LM Studio 局域网本地模型等。
   - **Anthropic Claude 原生协议**：使用 `/v1/messages`，原生支持 Extended Thinking 思考链、Prompt Caching 与原版 PDF 输入。
   - **Google Gemini 原生协议**：使用 `:streamGenerateContent?alt=sse`，原生支持多模态图像、PDF 文档及思考过程。
   - **智能端点解析与连接韧性**：自动处理 `/v1` 补全与多版本路径（结尾加 `#` 强制原始路径）；支持自定义敏感/普通 HTTP Header、多 API Key 轮换池、自定义流式空闲超时、指数退避重试与模型列表一键拉取。

2. **单聊切换、多模型并发对比（Arena）与圆桌群聊**
   - **单聊模式**：同一对话内随时切换不同服务商与协议接力回答，自动完成跨协议上下文转换。
   - **多模型并发对比（Arena）**：一次提问同时并发请求 2–4 个模型，支持**标签切换**与**并排横滑**两种视图；可指定上下文追问主回复，或选择任意模型进行**裁判综合汇总（Judge Synthesis）**。
   - **AI 圆桌群聊、独立人物档案与好友持续记忆**：支持配置多角色群聊、人物参考资料片段、从浏览器粘贴正文或导入本地文件作为人物参考资料、「从书中创建好友」按阅读进度防剧透伴读，以及跨一对一私聊与圆桌群聊共享的好友持续记忆（关系小结 + 最多 25 条共同记忆，严格按角色模型与章节防剧透隔离，并随备份与 WebDAV 加密同步）。

3. **本地书架与 FTS5 全文知识库检索**
   - 导入本地 `TXT` / `MD`（Markdown）/ `EPUB` / `PDF`（支持扫描件本地 `Vision` 离线 OCR）/ `DOCX` / `XLSX` / `PPTX`，按章节分片存储于本地 CAS 文件仓并按需读取；按会话或助手预设绑定最多 12 本参考书目。
   - 使用事件驱动后台增量索引与 **Contentless-Delete SQLite FTS5**（`content='', contentless_delete=1`）执行毫秒级 BM25 全历史消息及知识库检索，不冗余复制原文列，仅对命中结果回源切片定位精确章节/页码摘录。

4. **推理思考、多模态附件、文档扫描与语音纪要**
   - 原生解析思考链与流式 `<think>` 标签；Markdown 支持表格、嵌套列表、代码高亮与 [SwiftMath](https://github.com/mgriebling/SwiftMath) 后台 CoreGraphics 异步 LaTeX 公式排版；`html` / `svg` / `mermaid` 支持离线沙盒 `WKWebView` 实时预览与按需截图导出。
   - 支持相机拍照、文档扫描（`VNDocumentCameraViewController` + 本地 `Vision` OCR 一键转 `.txt` 省识图 Token）、`DOCX` / `XLSX` / `PPTX` / `PDF` 离线文本提取。
   - 录音面板支持实时波形、暂停续录、Whisper 云端转写与 iOS `SFSpeechRecognizer` 本地免费兜底，以及云端 / 系统语音朗读（TTS）。

5. **联网搜索、智能工具与系统深度集成**
   - **联网搜索**支持服务商原生 Grounding 和 Tavily、Exa、Brave、SearXNG。选择「读取网址」会将确认的公开 HTTPS 网址交给 Tavily，获取的正文可供回答模型使用。
   - **智能工具**支持文档检索、联网搜索、经确认的记忆写入和远程 MCP 工具。MCP 调用展示接收地址与参数。启用 BYOK 向量检索后，查询词与候选书籍片段会发送给选定的向量服务。
   - **系统集成**：提供 **Share Extension（`iOSBoxShare`）**、**快捷指令（AppIntents）**、**桌面/锁屏小组件与灵动岛（`iOSBoxWidgets`）**、**Spotlight 深链检索**（默认关闭，显式开启）以及 **Face ID / 密码隐私锁与后台防窥遮罩**。

6. **上下文精细控制、助手预设与用量测速账本**
   - 支持无损消息分支树、历史修订版本切换、从任意消息分叉新对话、清除上文分割线、单条移出上下文、滚动上下文摘要、引用追问与截断续写。
   - 支持全局个人长期记忆（最多 60 条、每条 1,000 字，可保存命名集合，套用到助手或会话，并在发送前逐条勾选）、能力路由（图片/代码模型）与故障降级备用链路。
   - 「用量与测速」账本统计输入/输出/缓存 Token、中位输出速率（`tok/s`）、首段/正文延迟与月度预算预警。

7. **纯本地直连、开放数据导出与未来跨平台互通**
   - **纯本地存储与内容寻址文件仓（CAS）**：无任何第三方中间服务器；API Key 与敏感请求头存入 iOS **Keychain**，轻量结构化索引存储于 **SwiftData**（支持 V9–V11 旧库原地升级），附件原件、预生成缩略图、长文本提取与书籍分片章节统一按 `SHA-256` 去重存储于 App Group 内容寻址文件仓（CAS）。
   - **多样化数据导出**：单条回复可复制或导出 PDF。会话支持 Markdown、分页 PDF 和分享长图，也支持批量归档导出。
   - **流式 `.fuguebackup` 双模备份 + WebDAV `Fugue/v2/` 端到端加密增量同步**：
     - **普通无密备份（`.fuguebackup`，`isEncrypted = false`）**：流式 ZIP 容器（`blobs/` 大对象去重 + 压缩状态清单），包含对话、分支树、附件、书架、摘录、记忆、预设、人物档案与用量账本，强制剥离所有 API Key、敏感请求头与非标准凭据路径（同时兼容导入 JSON 备份归档）。
     - **密码加密完整备份（`.fuguebackup`，`isEncrypted = true`）**：采用 `PBKDF2-HMAC-SHA256`（默认 600,000 次）+ `LZFSE` 压缩 + 逐条目独立随机 Nonce `AES-256-GCM`（绑定 AAD）后台流式打包（峰值堆内存 `< 25 MB`），完整携带数据与钥匙串凭据，可选带走未发送草稿，恢复前可按资料类别预览和选择（同时兼容导入旧版加密备份文件）。
     - **WebDAV 与 S3 兼容对象存储**支持向自选主机同步端到端加密的快照、去重附件和分片章节，包括 AWS S3、R2、B2 和 MinIO。客户端验证快照沿袭关系，通过条件写入发布新清单。[数据格式与并发规则](docs/data-interoperability.md)

---

## 运行与测试

### 环境要求

- **Xcode 16.4+ 或 Xcode 26+**（Swift 6；全工程及核心本地包 `Packages/FugueKit` — 含 `FugueCore`、`FugueLLM`、`FuguePersistence`、`FugueExtensionShared` — 均已启用 Swift 6 严格并发模式，`AppIntents` 前台续接模式已通过 `#if compiler(>=6.2)` 兼容 Xcode 16.4 与 Xcode 26+ 工具链）
- **iOS 18.0 / iPadOS 18.0 及以上系统**（Deployment Target `18.0`）
- 打开工程文件 `iOSBox.xcodeproj`

### 运行方式

1. 在 Xcode 中打开 `iOSBox.xcodeproj`
2. 选择 iPhone / iPad 模拟器或真机（真机运行需在 `Signing & Capabilities` 中为 `iOSBox`、`iOSBoxShare`、`iOSBoxWidgets` 选择同一开发团队并配置同一 App Group `group.$(IOSBOX_BUNDLE_ID)`）
3. 按 `Cmd + R` 运行

### 本地回归

运行以下命令检查 FugueKit、脚本测试、iOS 构建、各语言资源表同步以及 iOSBoxTests。可用 `DERIVED_DATA_PATH` 指定构建目录。

```bash
./scripts/local_regression.sh
```

完整本机回归使用 `RUN_UI_TESTS=1 ./scripts/local_regression.sh`。脚本依次在 iPhone、iPad 运行 UI 测试，设备限定的用例按测试中的条件跳过。运行前须安装 `~/.codex/bin/simulator-session.py`，脚本自动取得或沿用共享锁并校验分配的 UDID。手动指定 `IPHONE_DESTINATION` 或 `IPAD_DESTINATION` 时使用 `platform=iOS Simulator,id=<UDID>`，必须和分配结果一致。配置失效时先修复共享映射。GitHub Actions 保持关闭。

---

## 多语言（简体中文 / 繁體中文 / English / English (US) / 日本語）

- 代码中的文案以简体中文书写（String Catalog 源语言 `zh-Hans`），各目标语言翻译拆分保存在 `scripts/l10n/`（`zh-Hans.json`、`en.json`、`en-US.json`、`zh-Hant.json`、`ja.json`），统一生成 `iOSBox/Localizable.xcstrings`、`iOSBox/InfoPlist.xcstrings` 与 `iOSBox/AppShortcuts.xcstrings`（主应用、分享扩展与小组件共享）。功能专用的 `ChatGPTConnection`、`TurnSaveStatus` 和 `MCPApproval` 三张表直接维护在 `iOSBox/*.xcstrings` 中，并随编译结果校验。
- 系统语言匹配简体中文（`zh-Hans`）、繁体中文（`zh-Hant`）、美式英语（`en-US`）、英语（`en`）或日语（`ja`）时自动切换，其他语言回退到英文（开发区域为 `en`）。
- 新增或修改文案后，编译工程生成 `.stringsdata`，更新 `scripts/l10n/<lang>.json` 并运行 `python3 scripts/generate_string_catalogs.py --extract-from <DerivedData/Build/Intermediates.noindex>` 校验并重新生成 String Catalog。
