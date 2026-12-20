# 夜奔（Fugue）v2 数据备份与跨平台同步规范

本文档定义了夜奔（Fugue）`v2` 的内容寻址持久化、流式 `.fuguebackup` 容器以及 WebDAV 增量冷热分包同步契约，作为跨 iOS / macOS / 桌面端互通的权威规范。

> 权威参考实现位于：
> - 内容寻址文件仓（CAS）：[CASBlobStore.swift](../Packages/FugueKit/Sources/FugueCore/Storage/CASBlobStore.swift)
> - `Fugue/v2/` 格式与加密原语：[FugueV2Format.swift](../Packages/FugueKit/Sources/FuguePersistence/Backup/FugueV2Format.swift)
> - 流式打包与 WebDAV 增量同步引擎：[WebDAV 同步](../iOSBox/Services/Sync/WebDAV/FugueV2WebDAVSyncEngine.swift)
> - 确定性书籍 ID 与分片章节清单：[BookChapterManifest.swift](../Packages/FugueKit/Sources/FuguePersistence/Books/BookChapterManifest.swift)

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

扫描任务在本机资料库旁保存受文件保护的 PDF 副本和待识别页码，系统备份会排除此目录。应用回到前台并解锁后自动续识别。备份和 WebDAV 使用已经入库的章节正文。识别完成、取消任务或删除书籍都会清理工作副本；整本无字时可保留副本重试，关闭提示后清理。

---

## 4. 增量同步与并发锁规则

1. 新加密 ZIP 的 KDF（`kdf.json`）和清单均声明 `formatVersion = 3`，保留冷热状态固定文件名及原有 AAD。新版 WebDAV 的远端清单（`manifest.enc`）声明 `formatVersion = 3`（AAD 使用 `fugue.v2.revisioned-manifest`），但 WebDAV 远端 `kdf.json` **固定要求 `formatVersion = 2`**（严格校验 `2...2`，不接受 `3`）。客户端同时兼容读取既有格式 2 的加密 ZIP、固定路径的远端清单和正文。只支持格式 2 的客户端无法解密格式 3 的远端清单。
2. 新加密清单中 `usesKeyedBlobNames = true` 时，附件文件名为 `hex(HMAC-SHA256(key, UTF8("fugue.blob.name." + lowercaseSHA256))) + ".enc"`，AAD 与明文摘要校验沿用格式 2。清单只引用当前快照需要的文件。迁移已有远端目录后，先前版本的历史文件会保留。
3. 新远端清单中 `usesRevisionPaths = true` 时，冷热正文分别存为 `hot-<hotRevisionDigest>.enc` 和 `cold-<coldRevisionDigest>.enc`。读端解密后校验明文摘要。首次创建 KDF 使用 `If-None-Match: *`。完成附件与正文上传后，通过条件 PUT 或 WebDAV 锁发布清单。
4. 默认配置 `Fugue/fugue-sync.enc.json` 继续对应 `Fugue/v2`。自定义名如 `Fugue/work.json` 对应 `Fugue/work.json.sync/v2`。如需继续使用旧版本把多个文件名合并到的目录，可显式配置 `Fugue/v2`。
5. 首次连接已有云端清单时，在高级同步操作中输入从可信设备独立取得的快照校验码。清单用认证加密保存当前版本及最多 256 个前序版本。客户端保存本机检查点，并拒绝缺少受信任前序的快照。如果旧客户端覆盖了清单，或前序跨度超过可验证范围，应从数据正确的可信设备向新的同步目标发布基线。已有目录没有校验码时，可在可信设备上使用显式覆盖发布基线。
6. 非加密 `.fuguebackup` 与明文 JSON 导出强制剔除所有 API Key、敏感自定义请求头（仅保留 `isSecret = true` 占位）及非标准路径或带凭据的 URL。恢复后云端服务商保持停用，直至用户补全凭据。
7. 本机加密完整备份通过 `memoryCollections` 保存命名记忆集合，恢复时仅保留仍存在的记忆 ID。WebDAV 自动同步主动省略 `memoryCollections`，集合名称和归组仅在本机管理。

本地数据库 V18 为收藏增加排序日期。首次打开可写旧库时，按每批至多 128 条补齐，意外中断后从未完成的收藏继续。优先保留原收藏时间，旧消息缺失该字段时使用消息创建时间。V19 增加书籍引用标记。该日期与书籍引用标记均为本机索引，不参与备份或同步，恢复时从消息元数据重新生成。旧消息没有引用标记时仍按原元数据读取，避免升级后丢失引用关系。

本地数据库 V17 新增 WorkspaceRecord。项目成员仍携带项目设置、笔记和待办。手动加密备份的热数据增加可选 workspaceDocuments 和 standaloneProjects，分别保存成果文档（含至多十个历史正文）和没有成员的独立项目。恢复预览分别列出工作区文档、独立项目和 MCP 服务器。未勾选的类别不会导入。恢复按 ID 合并，保留现有独立项目，正文或历史冲突的文档作为副本恢复。普通备份及 WebDAV 导出不包含这两个字段。搜索条件、处理指令和书籍版本关联只保存在本机。旧版客户端忽略这些新字段，经旧版重新导出后可能丢失。

WebDAV 同步在热数据的可选 `restorations` 中记录明确恢复的实体 ID、类别和带小数的时间戳。恢复与对应内容一起传输。仅当恢复晚于删除时才清除删除记录，同一时刻按删除处理。收到的恢复沿用原时间，重复同步不会让它覆盖后来的删除。旧客户端会忽略该字段，建议在所有设备升级后再跨设备恢复。

资料库索引现有收藏消息和阅读批注。新收藏在消息元数据中另存收藏时的正文，旧记录没有快照时展示当前正文。带出处的 Markdown 用于阅读和交流，不是还原归档，也不导出个人记忆。换设备要继续回到原书或原对话，请用完整备份并选择对应内容；如果未恢复原书，已导入的摘录仍可读取和引用，但不会显示可跳转的原文入口。
8. 旧单文件备份需要在高级选项中显式确认恢复。选择可信来源并完成合并后，后续同步可创建新版清单，原单文件继续保留。
9. 旧版助手预设（`AssistantPreset`）及其关联数据保留用于历史存储、迁移和导入导出兼容，不再作为新建助手的入口。`PresetKnowledgeStore` 同时仍服务于现行的命名记忆集合，不能按废弃组件删除。

### WebDAV 上传时如何核对附件

当前快照与远端清单共有至少 8 个使用密钥命名的附件或章节时，iOS 客户端对 `blobs/` 发一次 `Depth: 1` 的 `PROPFIND`。目录响应中明确列为普通文件的直接子项可省去逐个 `HEAD`。目录漏列、拒绝列举或响应超过 4 MiB 时，客户端逐个确认缺项，必要时从本机补传。发布时，客户端按账号和目录在加密清单中保存已通过回读校验的附件强 ETag。普通推送和自动同步发布前会回读本次快照引用的附件。对于复用的文件，客户端验证 AES-GCM 认证与明文 SHA-256。对于本次上传的文件，客户端核对回读的密文。强 ETag 用于对象版本比较和条件请求。WebDAV 日志记录每轮同步的上传和下载正文总字节数。已列出的 2 MiB 内文件最多同时回读四件，较大的文件及上传串行处理。客户端随后回读已发布的清单和密钥派生参数，通过校验后才登记为成功。同一次上传中可以复用已确认的父目录。 [RFC 4918 §9.1](https://www.rfc-editor.org/rfc/rfc4918#section-9.1)

已有本机可信检查点时，可以在 WebDAV 的「高级同步操作」中选择「本次增量推送」。当认证清单与该检查点一致时，客户端会检查快照中已有附件和未变冷归档是否仍存在，省去下载这些文件正文的流量。WebDAV 需要当前强 ETag 与先前回读记录相符，缺少或更换强 ETag 时会重新下载核对。新增和补传的文件仍须回读，发布的清单及 KDF 也须回读确认。远端如果保留文件名却替换了内容，此次推送可能成功，客户端下载该对象时会检出认证或摘要错误。该选项只作用于本次操作。

### WebDAV 旧修订回收

- 新发布的冷热正文可带随机 `webDAVRevisionID`。文件名仍使用完整明文的 SHA-256。格式 3 客户端可继续按摘要读取。支持回收的客户端只有在使用强 ETag 或独占锁条件提交后续清单时，才能续用当前修订的身份。重新发布曾经退役的内容时使用新身份。
- 格式 3 的加密清单可包含 `revisionRetention`，其中记录账号和发布路径的摘要、当前受跟踪的正文及已退役文件的强 ETag。只有在条件提交中被替换且记录完整的正文才会进入回收。首次在后续读取清单时，以服务器 HTTP `Date` 记录观察到退役的时间。至少等待 30 天，并保护冷热各两份最近退役的记录。
- 每次同步最多核对四个候选文件。只有新清单成功发布、当前冷热正文仍存在、服务器返回一致的强 ETag，而且只读探测确认服务器会检查跨文件的 WebDAV `If` 条件，才尝试回收。每次 `DELETE` 同时提交对应文件的 `If-Match` 和当前清单的 `If` 条件。回收请求不跟随重定向。候选被替换、条件失败或服务器不支持时，正常发布结果仍有效。
- 旧单文件备份、固定文件、手动导出的备份、附件对象、未证实发布过的文件和没有退役记录的历史正文会保留。旧格式 3 写入端可忽略附加记录。记录丢失后的历史文件继续保留。支持回收的客户端遇到读到过期清单且正文已回收时，会用最新的已验证清单重试一次。
