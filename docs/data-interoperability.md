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
| **密码加密完整备份（`.fuguebackup`）** | 流式 ZIP 容器（`kdf.json` 中 `isEncrypted = true`） | 是（含主/备 Key、敏感 Header、Tavily Key、完整地址与可选草稿） | 逐条目流式压缩+AEAD 加密写入临时磁盘文件（峰值堆内存 `< 25 MB`） |
| **WebDAV `Fugue/v2/` 端到端加密同步** | 远端 `v2/` 目录结构 | 是（含 `SyncTombstone` 与逐消息 `messageChanges`） | 复用远端 `kdf.json`，`blobs/<sha256>.enc` 永不重传，超过 30 天未动历史放入 `cold-archive.enc` 低频增量更新 |

---

## 2. 统一目录与 ZIP 逻辑布局（`Fugue/v2/`）

本地 `.fuguebackup`（ZIP）与 WebDAV 远端 `Fugue/v2/` 目录采用完全一致的文件结构：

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

所有客户端必须按如下规范 JSON 计算书籍主 ID，确保跨端同书 UUID 一致且后台 OCR 增量识别不破坏引文锚点：

1. 将 `[BookChapter]` 按 Key 字典序（`text`、`title`）且不转义 `/`（`[.sortedKeys, .withoutEscapingSlashes]`）编码为 UTF-8 JSON。
2. 取 `SHA-256` 前 16 字节 `b[0..<16]`，掩码 `b[6] = (b[6] & 0x0F) | 0x80` 与 `b[8] = (b[8] & 0x3F) | 0x80` 构造 UUID。
3. 数据库与清单中仅保存每章元数据 `BookChapterMeta`（`index`、`title`、`byteSize`、`utf16Length`、`blobDigest`、`previewSnippet`），章正文作为独立 `CAS` 文件按需读取。

---

## 4. 增量同步与并发锁规则

1. **只传增量**：推送时对比远端 `manifest.enc` 的 `knownBlobDigests` 与 `coldRevisionDigest`：
   - 远端已存在的 `<sha256>` **绝不重复上传**；
   - `coldRevisionDigest` 未变时跳过 `cold-archive.enc` 上传；
   - 常规发消息仅上传几十 KB 的 `hot-state.enc` 与最新 `manifest.enc`。
2. **原子提交顺序**：必须先完成新增 `blobs/<sha256>.enc`、`cold-archive.enc`（如有变更）与 `hot-state.enc` 的写入，**最后**使用 `If-Match: <manifestETag>`（新建时 `If-None-Match: *`，若服务器无强 ETag 则使用 WebDAV `LOCK`/`UNLOCK`）提交 `manifest.enc`。
3. **明文导出安全红线**：非加密 `.fuguebackup` 与明文 JSON 导出强制剔除所有 API Key、敏感自定义请求头（仅保留 `isSecret = true` 占位）及非标准路径/带凭据 URL，并在恢复后将云端服务商保持停用状态直至用户补全凭据。
4. **个人记忆集合与迁移兼容（`memoryCollections`）**：加密备份、WebDAV `Fugue/v2/` 同步及 legacy v8 导入均携带 `memoryCollections`（通过 `restoreMemoryCollections` 幂等恢复；非加密分享草稿则主动省略 `memoryCollections`）。
