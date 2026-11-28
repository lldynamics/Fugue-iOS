# 夜奔（Fugue）v2 数据备份与跨平台同步规范

本文档定义了夜奔（Fugue）`v2` 的内容寻址持久化、流式 `.fuguebackup` 容器以及 WebDAV 增量冷热分包同步契约，作为跨 iOS / macOS / 桌面端互通的权威规范。

> 权威参考实现位于：
> - 内容寻址文件仓（CAS）：[CASBlobStore.swift](file:///Users/cl/Documents/Project/iosbox/Packages/FugueKit/Sources/FugueCore/Storage/CASBlobStore.swift)
> - `Fugue/v2/` 格式与加密原语：[FugueV2Format.swift](file:///Users/cl/Documents/Project/iosbox/Packages/FugueKit/Sources/FuguePersistence/Backup/FugueV2Format.swift)
> - 流式打包与 WebDAV 增量同步引擎：[FugueV2SyncEngine.swift](file:///Users/cl/Documents/Project/iosbox/iOSBox/Services/FugueV2SyncEngine.swift)
> - 确定性书籍 ID 与分片章节清单：[BookChapterManifest.swift](file:///Users/cl/Documents/Project/iosbox/Packages/FugueKit/Sources/FuguePersistence/Books/BookChapterManifest.swift)

---

## 1. 导出与同步能力矩阵

| 能力 | 容器格式 | 包含凭据 | 核心特性 |
|---|---|---|---|
| **普通无密备份（`.fuguebackup`）** | 流式 ZIP 容器（`kdf.json` 中 `isEncrypted = false`） | 否（自动剥离 API Key、敏感 Header 与私有路径） | 大附件与书稿按 SHA-256 去重存入 `blobs/`，明文状态压缩 |
| **密码加密完整备份（`.fuguebackup`）** | 流式 ZIP 容器（`kdf.json` 中 `isEncrypted = true`） | 是（含主/备 Key、敏感 Header、Tavily Key、完整地址与可选草稿） | 逐条目压缩及加密，校验成功后发布临时文件 |
| **WebDAV `Fugue/v2/` 端到端加密同步** | 远端 `v2/` 目录结构 | 是（含 `SyncTombstone` 与逐消息 `messageChanges`） | 复用远端密钥参数和已发布的文件，30 天以前的会话按冷归档修订保存 |

---

## 2. 统一目录与 ZIP 逻辑布局（`Fugue/v2/`）

旧版格式 2 的布局如下。新版加密文件和远端修订的差异见下文。

```text
Fugue/v2/
├── kdf.json                  # formatVersion=2, algorithm="PBKDF2-HMAC-SHA256", iterations=600000, saltBase64, isEncrypted
├── manifest.enc (或 .json)   # hotRevisionDigest, coldRevisionDigest, knownBlobDigests[], hotConversationIDs[], coldConversationIDs[]
├── blobs/
│   └── <sha256>.enc (或无后缀) # CAS 大对象：附件原图/PDF、缩略图、长文本提取、书籍分片章节
├── hot-state.enc (或 .json)  # 近 30 天活跃会话 + 服务商/预设/人物/记忆/摘录/书目清单/墓碑/凭据
└── cold-archive.enc (.json)  # 超过 30 天未变动的历史会话归档（无冷会话时可省略）
```

### 加密参数与 AAD 绑定

- **KDF**：`PBKDF2-HMAC-SHA256`，默认 `iterations = 600_000`（合法校验范围 `10_000...2_000_000`），16 字节随机 `salt`，派生 256-bit 对称密钥。
- **状态压缩与加密**：`hot-state.enc`、`cold-archive.enc`、`manifest.enc` 先进行 `LZFSE` 压缩，再使用随机 12-byte Nonce `AES-256-GCM` 加密，AAD 分别为 UTF-8 字符串：
  - `"fugue.v2.manifest"`
  - `"fugue.v2.hot-state"`
  - `"fugue.v2.cold-archive"`
- **CAS 大对象独立加密**：每条 `blobs/<sha256>.enc` 使用独立随机 12-byte Nonce 进行 `AES-256-GCM` 加密，AAD 固定为 `"fugue.v2.blob:<lowercase-sha256>"`。解包校验明文 `SHA-256` 必须等于文件名的 `<sha256>`。

---

## 3. 确定性书籍 ID（`BookVolume.id`）契约

普通书籍的主 ID 由章节内容决定。渐进式 PDF 导入使用原始 PDF 全部字节计算主 ID，首轮识别为待补页预留章节位置。后续识别填入原位置，既有引文与阅读范围沿用原序号。旧备份中的稳定书籍 ID 保留；遇到同 ID 但内容不同的已存 PDF，恢复时按新内容 ID 另存。

1. 普通书籍将 `[BookChapter]` 按 Key 字典序（`text`、`title`）且不转义 `/`（`[.sortedKeys, .withoutEscapingSlashes]`）编码为 UTF-8 JSON。
2. 取 `SHA-256` 前 16 字节 `b[0..<16]`，掩码 `b[6] = (b[6] & 0x0F) | 0x80` 与 `b[8] = (b[8] & 0x3F) | 0x80` 构造 UUID。
3. 数据库与清单中仅保存每章元数据 `BookChapterMeta`（`index`、`title`、`byteSize`、`utf16Length`、`blobDigest`、`previewSnippet`），章正文作为独立 `CAS` 文件按需读取。

---

## 4. 增量同步与并发锁规则

1. 新加密 ZIP 的 KDF 和清单声明格式 3，保留冷热状态固定文件名及原有 AAD。新版 WebDAV 清单声明格式 3，AAD 使用 `fugue.v2.revisioned-manifest`。客户端读取既有格式 2 的加密 ZIP、固定路径的远端清单和正文。旧客户端无法解密新版远端清单。跨设备共享此目录前，应升级所有参与同步的客户端。
2. 新加密清单中 `usesKeyedBlobNames = true` 时，附件文件名为 `hex(HMAC-SHA256(key, UTF8("fugue.blob.name." + lowercaseSHA256))) + ".enc"`，AAD 与明文摘要校验沿用格式 2。清单只引用当前快照需要的文件。迁移已有远端目录后，先前版本的历史文件会保留。
3. 新远端清单中 `usesRevisionPaths = true` 时，冷热正文分别存为 `hot-<hotRevisionDigest>.enc` 和 `cold-<coldRevisionDigest>.enc`。读端解密后校验明文摘要。首次创建 KDF 使用 `If-None-Match: *`。完成附件与正文上传后，通过条件 PUT 或 WebDAV 锁发布清单。
4. 默认配置 `Fugue/fugue-sync.enc.json` 继续对应 `Fugue/v2`。自定义名如 `Fugue/work.json` 对应 `Fugue/work.json.sync/v2`。如需继续使用旧版本把多个文件名合并到的目录，可显式配置 `Fugue/v2`。
5. **明文导出安全红线**：非加密 `.fuguebackup` 与明文 JSON 导出强制剔除所有 API Key、敏感自定义请求头（仅保留 `isSecret = true` 占位）及非标准路径/带凭据 URL，并在恢复后将云端服务商保持停用状态直至用户补全凭据。
6. 本机加密完整备份通过 `memoryCollections` 保存命名记忆集合，恢复时仅保留仍存在的记忆 ID。WebDAV 自动同步主动省略 `memoryCollections`，集合名称和归组仅在本机管理。
