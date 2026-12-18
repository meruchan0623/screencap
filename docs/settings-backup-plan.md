# 设置界面、数据保留与 WebDAV 备份：修改计划

日期：2026-12-17。范围：设置窗口、主窗口的设置入口、三类数据的保留时间、WebDAV 备份、MCP 接入指引，以及设置里的全部文案。

## 现状

- 设置窗口是 `AppDelegate.showSettings()` 里的一个 `NSWindow`，内容是 `SettingsView`（一个 grouped `Form`）。工作区里还有一版没提交的改动：在 Form 上方用 SwiftUI 按钮自己画了一排"选项卡"（通用、模型、截屏、AI 代理、备份、继续工作）。它看起来像，但不是系统的工具栏选项卡。
- 主窗口工具栏里没有设置按钮，只能从菜单栏图标右键菜单或 ⌘, 打开设置。
- 保留时间：`CaptureRetention` 每小时删掉 14 天前的截屏记录，截图、缩略图和屏幕文字一起删（`AgentTools.retentionDays = 14`，写死）。时段摘要有单独的保留时间（`AnalysisSettings.hourRetentionDays = 90`、`dayRetentionDays = 365`），选项放在"模型"里的"摘要"分组。
- 备份只支持 S3 兼容存储：`ObjectStore` 协议（put/get/delete/list/contains）+ `S3Client`。`BackupService`、`BackupRestore`、`BackupKeyStore` 都只依赖 `ObjectStore`，所以加一种存储只需要再实现一个 `ObjectStore`。
- MCP：AI 代理分组里有三个开关、每个代理一个"连接"按钮和一条手动连接 Claude Code 的命令。完整说明只在 `docs/agents.md`。

## 1. MCP 接入指引：放在设置 › AI 代理

结论：放在设置里合适，具体放在"AI 代理"这一页，接在开关和"连接"按钮下面。

理由：
- 接入要做的三件事（打开"允许读取"、点"连接"、去代理里问一句）都在这一页完成，指引和它要操作的控件挨在一起，不用来回切。
- 最常见的问题是"连上了但读不到"，原因几乎都是开关没开。指引放在开关旁边，能直接说清楚。
- 手动配置要用到这台 Mac 上 Screencap 的真实路径，设置页能现场生成带正确路径的配置片段并一键复制，文档做不到。

备选位置（如果之后觉得设置页太长）：帮助菜单加一项"连接 AI 代理…"，打开同一页；或者引导流程最后加一步。这两个都只是入口，内容仍然放在 AI 代理页，这次不做。

内容：一句话说明 MCP 是什么；三步上手；按代理给出手动配置（Claude Code 命令、Claude Desktop / Cursor / VS Code / Windsurf 的 JSON、Codex 的 TOML、其他客户端的命令和参数），每段带"复制"；最后说怎么确认已经连上（`Screencap mcp status`、"最近读取"列表）。配置片段在 `ScreencapCore` 里生成，便于测试。

## 2. 选项卡改成 macOS 原生样式

用 AppKit 的 `NSTabViewController`，`tabStyle = .toolbar`，窗口 `toolbarStyle = .preference`。这就是系统设置类窗口用的那种工具栏选项卡：图标在上、文字在下，选中项高亮，窗口标题跟着变成当前页的名字。每一页是一个 `NSHostingController`，里面是 SwiftUI 的 grouped `Form`。

- 记住上次打开的页。
- 切换语言后，选项卡文字和窗口标题立刻跟着变。
- 所有页共用同一份内存里的 `Settings`，在一页里改动不会被另一页的旧副本覆盖。
- 删掉工作区里那版手绘的选项卡条。

## 3. 设置入口：搜索框右边的圆形齿轮

主窗口工具栏中间那一项改成"搜索框 + 齿轮按钮"。按钮沿用现有的 `RoundIconButton`（圆形、悬停变深），图标 `gearshape`，悬停提示"设置 ⌘,"。点击调用 `AppDelegate.showSettings()`，通过 `AppModel.openSettings` 闭包接进去。菜单栏面板不改（它的右键菜单里已经有设置）。

## 4. 设置项分得更细

从 6 页拆成 8 页：

| 页 | 内容 |
|---|---|
| 通用 | 外观（主题、语言、网站图标）、登录时打开、更新 |
| 截屏 | 截屏间隔及说明 |
| 隐私 | 永远不截的内容、排除的应用、排除的网站、今天跳过了多少 |
| 存储 | 只保留文字、截图 / 屏幕文字 / 每小时摘要 / 每日摘要各自的保留时间 |
| 模型 | 理解、时段分析、摘要（去掉保留时间）、用量 |
| AI 代理 | 访问开关、连接代理、接入指引、最近读取 |
| 继续工作 | 不变 |
| 备份 | 存储类型、连接信息、恢复密钥、状态 |

## 5. 数据保留时间

新增 `Settings.retention: RetentionSettings`：

- `screenshotDays`（默认 14）：超过就删截图和缩略图文件，截屏记录和屏幕文字留着，搜索照样能搜到，只是看不到图。
- `textDays`（默认 14）：超过就删整条截屏记录，连同屏幕文字和搜索索引（就是现在的行为）。
- 摘要沿用 `AnalysisSettings.hourRetentionDays` / `dayRetentionDays`，选项从"模型"页挪到"存储"页。

规则：
- 截图不能比文字留得久（记录删了，图也就没了）。实际生效的截图天数是 `min(screenshotDays, textDays)`；界面上把文字天数调短时，截图天数跟着调短，并说明原因。
- 还没读完文字的截图不删，等文字读出来再删，避免丢内容。
- 活动和线索不受影响，一直保留。
- 只清理这台 Mac 上的数据；已经备份出去的旧截图不会因此从备份里删除（这和现在的 14 天清理一致）。
- 删除逻辑放进 `ScreencapCore`（截止时间计算、`pruneFrames`），`CaptureRetention` 只负责定时调用，这样能写单元测试。
- MCP `status` 里的 `settings.retention_days` 保留（等于文字天数），新增 `screenshot_retention_days`；技能说明同步改。

选项：截图 1、3、7、14、30、60、90 天；屏幕文字 7、14、30、60、90、180、365 天；摘要沿用现有选项。"只保留文字"（原纯文本模式）也放在这一页，打开后截图保留时间那一项不可选。

## 6. WebDAV 备份

- `BackupProvider` 加 `.webDAV`；`BackupSettings` 加 `webDAVURL`、`webDAVUsername`；密码存钥匙串新账户 `backup-webdav-password`。
- 新增 `WebDAVClient: ObjectStore`：Basic 认证；`PUT` 前按需 `MKCOL` 建目录；`GET`；`DELETE`（不存在也算成功）；`PROPFIND Depth: 1` 逐层列目录（很多服务不支持 `Depth: infinity`）；找不到时抛 `S3Error.notFound`，让恢复流程不用改。地址规则和 S3 一样：只接受 HTTPS，HTTP 只允许连本机。
- 新增 `BackupStores.make(settings:secret:)` 工厂，`BackupDriver`、设置里的"检查连接"、命令行 `backup-once` / `restore` 都改用它。
- 加密不变：上传前在本机用 AES-256-GCM 加密，WebDAV 服务器只能看到文件名和大小。
- 新增 `scripts/fake-webdav.py`（本地 WebDAV 服务器），用于端到端验证备份和恢复。

## 7. 文案

设置里所有中文文案在整合阶段统一用 humanizer-zh 处理：说清楚会发生什么、少用术语（OCR 写成"屏幕文字"，MCP 先解释一句），不写营销腔。英文文案同步改成同样直白的说法。格式占位符（`%@`、`%ld`、`%1$@`）保持原样和顺序。

## 并行分工

先由主代理放好共享接口桩（下表"准备"一行），保证并行期间整个工程能编译；之后四个子代理同时开工，每个文件只归一个子代理。

| 部分 | 负责 | 独占文件 |
|---|---|---|
| 准备 | 主代理 | `Support/RetentionSettings.swift`（桩）、`Support/Settings.swift` 加 `retention` 字段、`AppLocalization.swift` 改成合并多张中文表、四个 `AppLocalization+*.swift` 空表、把备份分组搬到 `UI/BackupPane.swift`、`UI/StoragePane.swift`（桩） |
| A 设置界面 | 子代理（高） | `UI/SettingsView.swift`、新 `UI/SettingsWindow.swift`、`App/AppMain.swift`、`UI/AppModel.swift`、`UI/MainView.swift`、`UI/ModelsSection.swift`、`UI/AppLocalization.swift`、`UI/AppLocalization+Settings.swift`、`UI/SnapshotRunner.swift` |
| B WebDAV 备份 | 子代理（高） | 新 `Backup/WebDAVClient.swift`、新 `Backup/BackupStores.swift`、`Support/Settings.swift`（准备之后）、`Support/Keychain.swift`、`App/BackupDriver.swift`、`CLI/BackupCommands.swift`、`UI/BackupPane.swift`、`UI/AppLocalization+Backup.swift`、新 `scripts/fake-webdav.py`、`Tests/.../BackupTests.swift`、新 WebDAV 测试 |
| C 数据保留 | 子代理（高） | `Support/RetentionSettings.swift`、`Store/AppDatabase+Captures.swift`、新 `Store/Retention.swift`、`App/CaptureRetention.swift`、`Agents/AgentStatus.swift`、`Agents/AgentToolDefinitions.swift`、`Agents/SkillText.swift`、`skills/screencap/SKILL.md`、`UI/StoragePane.swift`、`UI/AppLocalization+Retention.swift`、`Tests/.../StatusToolTests.swift`、新保留测试 |
| D MCP 指引 | 子代理（中） | `UI/AgentsSettings.swift`、`Agents/AgentInstall.swift`、`UI/AppLocalization+Agents.swift`、`Tests/.../AgentInstallTests.swift`、`docs/agents.md` |
| 整合 | 主代理 | 文案统一处理、`README.md`、`docs/development.md`、`project-context.md`、构建与验证 |

接口约定（并行期间不改签名）：

- `BackupSection(model: AppModel, backup: Binding<BackupSettings>, language: AppLanguage)`：A 放进"备份"页，B 改内部。
- `RetentionSection(retention: Binding<RetentionSettings>, analysis: Binding<AnalysisSettings>, textOnly: Binding<Bool>, language: AppLanguage)`：A 放进"存储"页，C 改内部。
- `AgentsSection(access: Binding<AgentSettings>, location: StoreLocation, language: AppLanguage)`：签名不变，D 改内部。
- 中文翻译：各自写进自己的 `L10n.zhHans*` 表，不碰别人的表。
- 各子代理用自己的构建目录（`swift build --scratch-path .build/agent-x`），避免抢同一个构建锁；编译错误如果出在别人负责的文件里，等一会儿再试，不去改。

## 验证

- 每个子代理：给新行为写单元测试（只用虚构数据），用自己的构建目录跑通相关测试。
- 整合后：`scripts/verify.sh`（先构建 debug 和 OCR helper，再跑全部测试，最后构建 release）。
- 界面：`--snapshot` 渲染各页截图检查布局；构建 App 后实际打开设置窗口，看选项卡样式和齿轮按钮。
- WebDAV：用 `scripts/fake-webdav.py` 对一个虚构的演示库跑 `backup-once` → `restore` → `compare-stores`，确认恢复结果一致。
- 数据保留：单元测试覆盖截图到期只删图、文字到期删记录、未读完文字的截图不删、截图天数不超过文字天数、旧设置能正常读取。

## 实施结果（2026-12-17）

按上面的分工完成，四个子代理并行，文件没有交叉。整合后 `scripts/verify.sh` 通过：debug 与 OCR helper 构建、519 个测试、release 构建。

和计划不一致的地方：

- `ModelsSection` 仍收一个只读的 `textOnly`：“发送少量截图”那一项在只保留文字时要变灰。开关本身已经移到“存储”页。
- “最近的问题”挪进了“时段分析”分组，原来的“理解”分组只剩这一行，就去掉了。
- `RetentionSection` 多了可选参数 `location`，用来显示截图占用的空间。
- 关掉设置窗口时，如果主窗口也没开，App 回到只在菜单栏的状态（和引导结束后一样）。这一条计划里没写。
- 设置窗口的大小不跨启动记忆。
- WebDAV 建目录是从最深一层往上试，减少重启后的请求数；遇到 401 会停 10 分钟，遇到 429/503 按 Retry-After 等待；上传并发 2（S3 仍是 4）。
- MCP `screenshot` 工具原来对没有截图的记录一律说“只保留文字模式”，现在会区分“截图已过保留期”。
- 原计划写的“备份里已有的不会删”不准确：每周快照只包含这台 Mac 上还在的内容，所以恢复时也不会带回已过期的记录；只是已经上传的截图文件不会从存储里删除。界面和 README 已按这个说法改正。

还没做的：

- 已过期截图在备份存储里的文件不会删除（和原来 14 天清理的行为一致），会一直占用存储空间。
- 屏幕文字过期时，如果原始记录被保留期内的重复截屏引用，重复截屏会一起失去文字（原有行为）。
- WebDAV 只用本地假服务器和单元测试验证过，没有连真实的坚果云、Nextcloud 或群晖。单个文件一次 PUT 上传，慢网络下大快照可能超过 600 秒超时。
- 设置窗口和齿轮按钮通过离屏渲染和代码检查验证，没有在运行中的 App 里手动点过。
- “继续工作”页里浏览器授权状态的那行文字仍是英文（原有问题）。
