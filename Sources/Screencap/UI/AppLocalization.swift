import Foundation
import Observation
import ScreencapCore

/// The language the UI shows, kept in memory so a lookup costs a lock and a dictionary read rather than decoding the
/// settings, and observable so every SwiftUI view that called `L10n.text(_:)` in its body redraws when it changes.
final class LanguageState: Observable, @unchecked Sendable {
  static let shared = LanguageState()

  private let registrar = ObservationRegistrar()
  private let lock = NSLock()
  private var stored: AppLanguage
  private var observer: (any NSObjectProtocol)?

  init(settings: SettingsStore = SettingsStore()) {
    stored = settings.current.language
    // Settings saved anywhere in the process (the Settings window, onboarding) land here.
    observer = NotificationCenter.default.addObserver(
      forName: UserDefaults.didChangeNotification, object: nil, queue: nil
    ) { [weak self] _ in
      self?.set(settings.current.language)
    }
  }

  var language: AppLanguage {
    registrar.access(self, keyPath: \.language)
    return lock.withLock { stored }
  }

  /// Takes effect at once on the main thread; from elsewhere it is handed to the main thread.
  func set(_ language: AppLanguage) {
    guard lock.withLock({ stored != language }) else { return }
    let apply: @Sendable () -> Void = { [self] in
      registrar.withMutation(of: self, keyPath: \.language) { lock.withLock { stored = language } }
    }
    if Thread.isMainThread { apply() } else { DispatchQueue.main.async(execute: apply) }
  }
}

enum L10n {
  /// The language the UI shows now. Reading it inside a SwiftUI body makes the view follow changes.
  static var language: AppLanguage { LanguageState.shared.language }

  /// The languages the person set for the whole Mac, not this app's own override (which `apply(toBundle:)` writes).
  private static let systemLanguages: [String] = {
    UserDefaults.standard.persistentDomain(forName: UserDefaults.globalDomain)?["AppleLanguages"] as? [String]
      ?? Locale.preferredLanguages
  }()

  static func isChinese(_ language: AppLanguage) -> Bool {
    switch language {
    case .system:
      return systemLanguages.first?.lowercased().hasPrefix("zh") == true
    case .english:
      return false
    case .chineseSimplified:
      return true
    }
  }

  static func text(_ english: String, language: AppLanguage) -> String {
    guard isChinese(language) else { return english }
    return zhHans[english] ?? english
  }

  static func text(_ english: String) -> String {
    text(english, language: language)
  }

  /// A sentence with values in it: `english` is the key, with `%@` (and `%d`, `%lld`) where values go, as
  /// `String(format:)` takes them; the translation keeps the same placeholders, numbered (`%1$@`) when it reorders.
  static func format(_ english: String, _ arguments: any CVarArg..., language: AppLanguage? = nil) -> String {
    let language = language ?? self.language
    return String(format: text(english, language: language), locale: locale(for: language), arguments: arguments)
  }

  /// The locale dates and numbers are written in, matching the UI's language.
  static var locale: Locale { locale(for: language) }

  static func locale(for language: AppLanguage) -> Locale {
    if isChinese(language) { return Locale(identifier: "zh_Hans_CN") }
    if Locale.current.language.languageCode == .english { return Locale.current }
    return Locale(identifier: "en_\(Locale.current.region?.identifier ?? "US")")
  }

  /// Makes the system's own strings in this app (standard menus, alerts, the update dialogs) and its date formats
  /// follow the chosen language from the next launch: macOS reads this app's `AppleLanguages` when it starts.
  static func apply(toBundle language: AppLanguage, defaults: UserDefaults = .standard) {
    switch language {
    case .system: defaults.removeObject(forKey: "AppleLanguages")
    case .english: defaults.set(["en"], forKey: "AppleLanguages")
    case .chineseSimplified: defaults.set(["zh-Hans"], forKey: "AppleLanguages")
    }
  }

  static func languageOptionTitle(_ option: AppLanguage, in current: AppLanguage) -> String {
    switch option {
    case .system: return isChinese(current) ? "跟随系统" : "System"
    case .english: return "English"
    case .chineseSimplified: return "简体中文"
    }
  }

  static func appearanceTitle(_ appearance: Appearance, in language: AppLanguage) -> String {
    guard isChinese(language) else { return appearance.rawValue }
    switch appearance {
    case .system: return "跟随系统"
    case .light: return "浅色"
    case .dark: return "深色"
    }
  }

  static func backupProviderTitle(_ provider: BackupProvider, in language: AppLanguage) -> String {
    guard isChinese(language) else { return provider.rawValue }
    return provider == .other ? "其他" : provider.rawValue
  }

  static func intervalTitle(_ seconds: Double, in language: AppLanguage) -> String {
    let whole = Int(seconds.rounded())
    if whole % 60 == 0, whole >= 60 {
      let minutes = whole / 60
      if isChinese(language) { return "\(minutes) 分钟" }
      return minutes == 1 ? "1 minute" : "\(minutes) minutes"
    }
    return isChinese(language) ? "\(whole) 秒" : "\(whole) seconds"
  }

  private static let zhHans: [String: String] = [
    // MARK: Settings window
    "Screencap Settings": "Screencap 设置",
    "Appearance": "外观与语言",
    "Theme": "主题",
    "Language": "语言",
    "Show site icons": "显示网站图标",
    "Each site's icon is fetched once from the site itself, so that site sees one request from your Mac. Off shows the browser's icon.":
      "每个网站的图标会从该网站获取一次，因此该网站会收到一次来自这台 Mac 的请求。关闭后显示浏览器图标。",

    // MARK: Settings: Understanding
    "Understanding": "智能整理",
    "Save": "保存",
    "Text-only mode: keep no screenshots, only screen text": "纯文本模式：不保留截图，只保留屏幕文字",
    "Each screenshot is deleted from this Mac once its text is read, and no screenshot goes to any model. Window titles, sites and screen text go to your model service only while period analysis is on, with keys and card numbers masked.":
      "每张截图在文字识别完成后即从这台 Mac 上删除，任何截图都不会发送给模型。只有开启时段分析时，窗口标题、网站和屏幕文字才会发送给你配置的模型服务，其中的密钥和卡号会被遮盖。",
    "Last problem: %@": "最近的问题：%@",

    // MARK: Period analysis: Settings
    "Period analysis": "时段分析",
    "Summarize my hours and days with my own model service": "用我自己的模型服务整理每小时和每天",
    "Without a model service, Screencap sorts the day on this Mac with on-device rules: capture, search and the day's threads work as before.":
      "没有配置模型服务时，Screencap 会在这台 Mac 上用设备端规则整理当天：截屏、搜索和当天的线索照常可用。",
    "SCREENCAP_ANALYSIS_* environment variables are set. The app ignores them; only the command line reads them.":
      "检测到 SCREENCAP_ANALYSIS_* 环境变量。App 会忽略它们，只有命令行会读取。",
    "Turn off period analysis?": "关闭时段分析？",
    "Turn Off and Delete Summaries": "关闭并删除摘要",
    "Turn Off, Keep Summaries": "关闭，保留摘要",
    "%ld summaries are on this Mac. Nothing more goes to the model service either way.":
      "这台 Mac 上有 %ld 条摘要。无论选哪一项，都不会再向模型服务发送内容。",
    "Service": "服务",
    "Protocol": "协议",
    "Address": "地址",
    "Model": "模型",
    "As the service names it": "按服务商给出的名称填写",
    "Key saved in the Keychain": "密钥已保存在钥匙串中",
    "API key": "API 密钥",
    "A service on this Mac may need no key.": "这台 Mac 上的服务可以不填密钥。",
    "The key is kept in the Keychain and shown nowhere. A new key, or removing it, takes effect with the next call.":
      "密钥保存在钥匙串中，不会在任何地方显示。保存新密钥或移除密钥后，从下一次调用起生效。",
    "Testing…": "正在测试…",
    "Test connection": "测试连接",
    "Preview what's sent": "预览发送内容",
    "Preparing…": "正在准备…",
    "What the last hour's call would send": "最近一小时的调用会发送的内容",
    "No hour with captures to preview yet.": "还没有可预览的、含截图记录的小时。",
    "The preview could not be built.": "无法生成预览。",
    "Images: %1$ld · about %2$ld tokens": "图片：%1$ld 张 · 约 %2$ld 个 token",
    "the service you enter": "你填写的服务",
    "Once an hour, Screencap sends that hour's window titles, sites (the host only), the screen text it has not sent before and the commands you typed to %1$@, with keys and card numbers masked and excluded apps and sites left out; once a day it sends the hours' summaries. %2$@ %1$@'s own data-retention terms apply. Summaries stay on this Mac for %3$ld days (hours) and %4$ld days (days).":
      "开启后，Screencap 每小时把这一小时的窗口标题、网站（只含域名）、此前未发送过的屏幕文字和你输入的命令发送到 %1$@，其中的密钥和卡号会被遮盖，排除的应用和网站不会发送；每天再发送各小时的摘要，用来写日摘要。%2$@ %1$@ 自己的数据保留规则适用。摘要在这台 Mac 上保留：小时摘要 %3$ld 天，日摘要 %4$ld 天。",
    "The Local tier sends nothing and writes summaries on this Mac.": "本地档不发送任何内容，摘要在这台 Mac 上写成。",
    "Lean sends up to about 1,500 tokens of new text an hour.": "省流档每小时最多发送约 1,500 token 的新文字。",
    "Standard sends up to about 8,000 tokens of new text an hour.": "标准档每小时最多发送约 8,000 token 的新文字。",
    "Detailed sends up to about 16,000 tokens of new text an hour and, if you allow it, a few screenshots.":
      "精细档每小时最多发送约 16,000 token 的新文字；如果你允许，还会发送少量截图。",
    "Summaries": "摘要",
    "Tier": "档位",
    "Local": "本地",
    "Lean": "省流",
    "Standard": "标准",
    "Detailed": "精细",
    "Daily token limit": "每日 token 上限",
    "Daily dollar limit": "每日美元上限",
    "Price per million input tokens ($)": "每百万输入 token 价格（美元）",
    "Price per million output tokens ($)": "每百万输出 token 价格（美元）",
    "At 80% of a limit the next hours use a lower tier, at 90% the lowest; at the limit hours are written on this Mac until midnight and sent the next day.":
      "用到上限的 80% 后，之后的小时降一档；用到 90% 降到最低档；达到上限后，到午夜前都在这台 Mac 上写成本地摘要，第二天再补发。",
    "Send a few screenshots (Detailed only)": "发送少量截图（仅精细档）",
    "Off in text-only mode: no screenshot goes to any model.": "纯文本模式下关闭：任何截图都不会发送给模型。",
    "At most one per stretch and 20 a day, only screens whose text was read and holds little, and never one with a masked key or card number.":
      "每个片段最多一张、每天最多 20 张，只发文字识别成功且文字很少的画面，含被遮盖的密钥或卡号的画面一律不发。",
    "Chat apps": "聊天软件",
    "Recommended": "推荐",
    "Full text": "全文",
    "Personal chats go by their name only, work chats by the text needed for their topic. A service on this Mac reads the full text.":
      "个人聊天只发送会话名，工作聊天只发送概括主题所需的文字。这台 Mac 上的服务读取全文。",
    "Chat apps' screen text goes to the service in full.": "聊天软件的屏幕文字会完整发送给服务。",
    "Keep hour summaries": "小时摘要保留",
    "Keep day summaries": "日摘要保留",
    "%ld days": "%ld 天",
    "%ld years": "%ld 年",
    "Rewrite captions written on this Mac": "改写设备端写的说明",
    "The hourly call also rewrites the titles and captions of that hour's activities that on-device rules wrote, at about 40 tokens each.":
      "每小时的调用会顺带改写这一小时内由设备端规则写的活动标题和说明，每个活动约 40 token。",
    "Analyse again after Forget": "忘记后重新分析",
    "Off: an hour whose summary is forgotten is written again on this Mac from what is left.":
      "关闭时，摘要被忘记的小时会在这台 Mac 上用剩下的内容重新写成本地摘要。",
    "Usage": "用量",
    "This month": "本月",
    "Backfill the last %ld days": "回填最近 %ld 天",
    "Backfill…": "回填…",
    "The last 24 hours are summarized when the service is first set up; earlier days only when you ask, after an estimate.":
      "首次配置服务时会自动整理最近 24 小时；更早的日子只在你要求并看过估算后才整理。",
    "Delete All Summaries…": "清除全部摘要…",
    "Backfill these days?": "回填这几天？",
    "Backfill": "回填",
    "Delete all summaries?": "清除全部摘要？",
    "Delete %ld Summaries": "删除 %ld 条摘要",
    "Every hour and day summary is removed from this Mac and from the backup. Screenshots, activities and threads stay.":
      "所有小时摘要和日摘要都会从这台 Mac 和备份中删除。截图、活动和线索会保留。",
    "Zhipu GLM": "智谱 GLM",
    "Custom": "自定义",
    "Use an https:// address. Plain http works only for a service on this Mac (localhost).":
      "请使用 https:// 地址。只有这台 Mac 上的服务（localhost）可以用 http。",
    "Sends to %1$@ · %2$@": "发往 %1$@ · %2$@",
    "Enter the service's address.": "请填写服务地址。",
    "Enter a model.": "请填写模型。",
    "Save the service's API key.": "请保存服务的 API 密钥。",
    "Writing summaries…": "正在写摘要…",
    "catching up": "正在补写",
    "the service is failing; hours wait and are retried": "服务出错；各小时会等待并重试",
    "today's limit is reached; hours are written on this Mac until midnight": "已达今天的上限；到午夜前在这台 Mac 上写成本地摘要",
    "%ld to update": "%ld 条待更新",
    "No calls: every summary is written on this Mac from a template.": "不调用模型：所有摘要都在这台 Mac 上按模板写成。",
    "About %1$ld calls, %2$@ tokens in and %3$@ out on a day of eight active hours (±50%%).":
      "按每天 8 个活跃小时计，约 %1$ld 次调用，输入 %2$@ token，输出 %3$@ token（±50%%）。",
    "About %@ a day.": "每天约 %@。",
    "%1$@ tokens in (%2$@ cached), %3$@ out · %4$ld calls": "输入 %1$@ token（缓存命中 %2$@），输出 %3$@ · %4$ld 次调用",
    "%ld interrupted": "%ld 次中断",
    "The size of the backfill could not be estimated.": "无法估算这次回填的大小。",
    "About %1$ld calls, %2$@ tokens in and %3$@ out, counted against the backfill budget, not today's.":
      "约 %1$ld 次调用，输入 %2$@ token，输出 %3$@ token，计入回填预算，不占今天的额度。",
    "The Keychain refused the key; nothing was saved.": "钥匙串拒绝保存密钥，未保存任何内容。",
    "Removed from the Keychain. Without a key, a remote service is not asked.": "已从钥匙串中移除。没有密钥时，不会再请求远程服务。",

    // MARK: Period analysis: Day and Inspector
    "Loose ends (%ld)": "未了事项（%ld）",
    "Summarized through %@": "已整理到 %@",
    "Summarized": "已整理",
    "on this Mac": "在这台 Mac 上",
    "updating": "正在更新",
    "Delete this day's summaries": "删除这天的摘要",
    "Delete this day's summaries?": "删除这天的摘要？",
    "Delete Summaries": "删除摘要",
    "The hour and day summaries of this day are removed from this Mac and from the backup. Screenshots, activities and threads stay.":
      "这天的小时摘要和日摘要会从这台 Mac 和备份中删除。截图、活动和线索会保留。",
    "This period": "本时段",
    "This hour is being summarized…": "正在整理这一小时…",
    "This hour has no summary yet.": "这一小时还没有摘要。",
    "Left off: %@": "停在：%@",
    "Written on this Mac": "在这台 Mac 上写成",
    "Written by %@": "由 %@ 写成",
    "Estimating…": "正在估算…",
    "Rewrite with Detailed tier": "用精细档重写",
    "Write this hour again with more of its text, after an estimate": "先估算，再用更多文字重写这一小时",
    "Needs a model service, set up in Settings": "需要先在设置中配置模型服务",
    "Delete Summary": "删除摘要",
    "Rewrite this hour with the Detailed tier?": "用精细档重写这一小时？",
    "Rewrite": "重写",
    "Analyse Again": "重新分析",
    "Ask the model service to write this hour's summary from what is left": "让模型服务根据剩下的内容重写这一小时的摘要",
    "Delete this period's summary?": "删除这段摘要？",
    "This hour's summary and the summary of its day are removed from this Mac and from the backup. The screenshots and the activity stay.":
      "这一小时的摘要及其所在那天的日摘要会从这台 Mac 和备份中删除。截图和活动会保留。",
    "The size of the call could not be estimated.": "无法估算这次调用的大小。",
    "About %1$@ tokens in and %2$@ out, counted against the backfill budget, not today's.":
      "约输入 %1$@ token，输出 %2$@ token，计入回填预算，不占今天的额度。",
    "About %@.": "约 %@。",

    // MARK: Settings: Capture
    "Capture": "截屏",
    "Capture interval": "截屏间隔",
    "Maximum time between captures when the screen and input are quiet. Activity changes still capture sooner.":
      "屏幕和输入都没有变化时，两次截屏之间的最长间隔。有操作或画面变化时仍会更早截屏。",
    "Captures older than 14 days are deleted from this Mac, with their screenshots and screen text. Activities and threads stay.":
      "超过 14 天的截屏记录会连同截图和屏幕文字一起从这台 Mac 上删除，活动和线索会保留。",
    "Open at login": "登录时打开",
    "Never capture": "从不截取",
    "Password managers and their web vaults, private browser windows": "密码管理器及其网页版密码库、浏览器隐私窗口",
    "Screencap knows the common password managers. If yours is missing, add it here.":
      "Screencap 已识别常见的密码管理器。如果你用的不在其中，请在这里添加。",
    "Remove": "移除",
    "Exclude an app": "排除某个应用",
    "Choose a running app": "选择正在运行的应用",
    "Add": "添加",

    // MARK: Settings: Agents
    "Agents": "AI 代理",
    "Let agents read my history": "允许代理读取我的历史记录",
    "Include screenshots": "包括截图",
    "Connected agents, such as Claude Code or Cursor, can search what was on your screen and read your days and threads when you ask them something. They send what they read to their own AI provider, and they cannot change anything in Screencap.":
      "已连接的代理（如 Claude Code 或 Cursor）在你向它们提问时，可以搜索你屏幕上出现过的内容，并读取你的每日记录和线索。它们会把读到的内容发送给各自的 AI 服务商，但无法修改 Screencap 中的任何内容。",
    "Claude Code by hand": "手动接入 Claude Code",
    "Copied": "已复制",
    "Copy": "复制",
    "Recent reads": "最近的读取",
    "Clear": "清除",
    "Working…": "正在处理…",
    "Disconnect": "断开连接",
    "Connect": "连接",
    "Checking…": "正在检查…",
    "Not installed": "未安装",
    "Not connected": "未连接",
    "Connected": "已连接",
    "Set to another Screencap": "已指向另一个 Screencap",
    "Connected Claude Code for all your projects and added the screencap skill. New Claude Code sessions can use it.":
      "已为你的所有项目连接 Claude Code，并添加了 screencap 技能。新的 Claude Code 会话即可使用。",
    "Connected Claude Desktop. Quit and reopen it to load Screencap.": "已连接 Claude Desktop。请退出并重新打开它以加载 Screencap。",
    "Connected Cursor and added the screencap skill. Restart Cursor if it is open.": "已连接 Cursor 并添加了 screencap 技能。如果 Cursor 正在运行，请重新启动它。",
    "Connected Codex and added the screencap skill. New Codex sessions can use it.": "已连接 Codex 并添加了 screencap 技能。新的 Codex 会话即可使用。",
    "Claude Code's claude command is not on this Mac.": "这台 Mac 上没有 Claude Code 的 claude 命令。",

    // MARK: Settings: Backup
    "Backup": "备份",
    "Back up to your own storage": "备份到你自己的存储",
    "Provider": "服务商",
    "Region": "区域",
    "Account ID": "账户 ID",
    "From the R2 overview page": "在 R2 概览页面查看",
    "Endpoint": "端点",
    "Bucket": "存储桶",
    "Access key ID": "访问密钥 ID",
    "Secret saved in the Keychain": "私有密钥已保存在钥匙串中",
    "Secret access key": "私有访问密钥",
    "The Keychain refused the secret; nothing was saved.": "钥匙串拒绝了该私有密钥，未保存任何内容。",
    "Check connection": "检查连接",
    "Hide": "隐藏",
    "Show recovery key": "显示恢复密钥",
    "Recovery key of an existing backup": "已有备份的恢复密钥",
    "Use": "使用",
    "Copied. Paste it into your password manager.": "已复制。请将它粘贴到你的密码管理器中。",
    "Saved in the Keychain.": "已保存在钥匙串中。",
    "Screenshots and history are encrypted on this Mac before upload, so the provider sees only object names, which carry dates, their sizes and upload times. The first backup into an empty bucket makes the key. Copy its recovery key into your password manager: another Mac needs it to read or continue the backup, and without it nobody can read the backup.":
      "截图和历史记录在上传前会先在这台 Mac 上加密，服务商只能看到对象名称（含日期）、大小和上传时间。首次备份到空存储桶时会生成密钥。请把它的恢复密钥复制到密码管理器中：另一台 Mac 需要它才能读取或继续这份备份；没有它，任何人都无法读取备份。",
    "Up to date as of %@": "截至 %@ 已是最新",
    "%ld uploads failed; they are retried later": "%ld 个上传失败，稍后会重试",
    "The endpoint must start with https://.": "端点必须以 https:// 开头。",
    "Fill in the bucket and both keys first.": "请先填写存储桶和两个密钥。",
    "Connected. The bucket holds a backup, so this Mac needs its recovery key.": "已连接。存储桶中已有备份，这台 Mac 需要它的恢复密钥。",
    "Connected. The bucket is empty and ready.": "已连接。存储桶为空，可以使用。",
    "Could not reach the bucket: %@": "无法访问存储桶：%@",

    // MARK: Settings: Resume
    "Resume": "继续工作",
    "Jump back into a thread": "跳回某条线索",
    "Off, the shortcut opens nothing and Screencap stops working out the places of each thread.":
      "关闭后，快捷键不会打开任何内容，Screencap 也会停止整理每条线索对应的位置。",
    "Shortcut": "快捷键",
    "Use ⌥Space": "使用 ⌥空格",
    "Type the shortcut…": "请按下快捷键…",
    "Asking…": "正在请求…",
    "Ask": "请求权限",
    "Open Settings": "打开设置",
    "To put you back on the right page, Screencap asks your browser which tabs are open. Without that it can only bring the browser's window forward.":
      "为了把你带回正确的页面，Screencap 会询问浏览器打开了哪些标签页。没有这项权限时，它只能把浏览器窗口调到前面。",
    "Places are worked out again every ten minutes.": "每十分钟重新整理一次位置。",
    "Rebuild now": "立即重建",
    "%ld places in %ld threads.": "%2$ld 条线索中共 %1$ld 个位置。",
    "Could not rebuild.": "无法重建。",
    "Places taken out of threads (%ld)": "已从线索中移除的位置（%ld）",
    "Out of %@": "移出自 %@",
    "Put back": "放回",
    "Hold ⌘, ⌥ or ⌃ with the key, or press escape to keep the shortcut you have.":
      "请在按键时按住 ⌘、⌥ 或 ⌃，或按 Esc 保留当前快捷键。",
    "Another app holds %@, so the palette opens with %@.": "另一个应用占用了 %@，因此改用 %@ 打开面板。",
    "Another app holds ⌥Space, so the palette opens with %@.": "另一个应用占用了 ⌥空格，因此改用 %@ 打开面板。",
    "No browser has been asked about yet.": "尚未询问过任何浏览器。",
    "macOS did not ask. Allow Screencap under Privacy & Security › Automation.": "macOS 没有弹出询问。请在“隐私与安全性 › 自动化”中允许 Screencap。",
    "Allowed: %@": "已允许：%@",
    "Refused: %@": "已拒绝：%@",
    "Allowed: %@ · refused: %@": "已允许：%@ · 已拒绝：%@",
    "Refused: %@. Change it in System Settings.": "已拒绝：%@。请在系统设置中更改。",

    // MARK: Settings: Updates
    "Updates": "更新",
    "Check for updates automatically": "自动检查更新",
    "Download and install updates automatically": "自动下载并安装更新",
    "Check Now": "立即检查",
    "The update installs the next time your screen locks, or when you quit Screencap.":
      "更新会在下次锁屏或退出 Screencap 时安装。",
    "Updates install while your screen is locked.": "更新会在锁屏时安装。",
    "Screencap asks before it installs an update.": "Screencap 会在安装更新前询问你。",
    "%@ Last checked %@.": "%@ 上次检查：%@。",
    "Update to %@…": "更新到 %@…",
    "Restart to Update to %@": "重新启动以更新到 %@",

    // MARK: Menus
    "Settings…": "设置…",
    "Check for Updates…": "检查更新…",
    "Quit Screencap": "退出 Screencap",
    "About Screencap": "关于 Screencap",
    "Hide Screencap": "隐藏 Screencap",
    "Resume capture": "恢复截屏",
    "Pause for 30 minutes": "暂停 30 分钟",
    "Pause for 1 hour": "暂停 1 小时",
    "Pause until tomorrow": "暂停到明天",
    "Capture now": "立即截屏",
    "Open Screencap": "打开 Screencap",
    "Edit": "编辑",
    "Undo": "撤销",
    "Cut": "剪切",
    "Paste": "粘贴",
    "Select All": "全选",
    "Find": "查找",
    "Window": "窗口",
    "Close": "关闭",
    "Minimize": "最小化",
    "Screencap could not open its data": "Screencap 无法打开它的数据",
    "Sorting stopped at %@: %@. Screenshots are still saved and are sorted once it works again.":
      "整理已于 %1$@ 停止：%2$@。截屏仍在保存，恢复正常后会继续整理。",
    "Sorting stopped at %@: %@. Screen text is still saved and is sorted once it works again.":
      "整理已于 %1$@ 停止：%2$@。屏幕文字仍在保存，恢复正常后会继续整理。",

    // MARK: Onboarding
    "Screencap remembers your day": "Screencap 帮你记住每一天",
    "It captures the screen when something holds still, reads it on this Mac, and turns your day into the threads of your work and play.":
      "画面停留时它会截取屏幕，在这台 Mac 上识别内容，并把你的一天整理成工作和生活的一条条线索。",
    "Get started": "开始使用",
    "Allow screen recording": "允许屏幕录制",
    "Screenshots and screen text are kept on this Mac. Password managers and their web vaults are never captured.":
      "截图和屏幕文字都保存在这台 Mac 上。密码管理器及其网页版密码库永远不会被截取。",
    "Allowed": "已允许",
    "Allow": "允许",
    "Allowed already? Reopen Screencap": "已经允许了？重新打开 Screencap",
    "Read window titles and pages": "读取窗口标题和页面",
    "With Accessibility, Screencap knows which document, chat or page was in front, without asking any app.":
      "有了辅助功能权限，Screencap 无需询问任何应用，就能知道前台是哪个文档、聊天或页面。",
    "Open System Settings": "打开系统设置",
    "Not now": "以后再说",
    "Jump back into your work": "跳回你的工作",
    "Press %@ to pick up a thread where you left it. To put you back on the right page, Screencap asks your browser which tabs are open — macOS will ask you to allow that once per browser.":
      "按 %@ 即可从上次离开的地方继续某条线索。为了把你带回正确的页面，Screencap 会询问浏览器打开了哪些标签页——每个浏览器 macOS 都会请你允许一次。",
    "Answer the dialogs macOS is showing…": "请回应 macOS 弹出的对话框…",
    "Continue": "继续",
    "Screencap is in your menu bar": "Screencap 在菜单栏中",
    "Click its icon, or press ⌥⌘S anywhere, to see today; press %@ to jump back into a thread. The first threads appear a few minutes after you start working.":
      "点按它的图标，或在任意位置按 ⌥⌘S 查看今天；按 %@ 跳回某条线索。开始工作几分钟后，就会出现第一批线索。",
    "Open today": "打开今天",

    // MARK: Menu bar panel
    "Today": "今天",
    "Nothing yet today.": "今天还没有内容。",
    "Search everything you have seen": "搜索你看过的一切",
    "Nothing on screen matched.": "屏幕内容中没有匹配项。",

    // MARK: Resume palette
    "Jump to a thread": "跳转到线索",
    "No threads to go back to yet": "还没有可以返回的线索",
    "No thread by that name": "没有这个名字的线索",
    "They appear here after you have worked in something for a few minutes.": "在某件事上工作几分钟后，它就会出现在这里。",
    "Drop this place": "移除此位置",
    "Back": "返回",
    "Places": "位置",
    "Split in two": "一分为二",
    "Brings back %@": "将恢复 %@",
    "What return brings back": "按回车将恢复的内容",
    "nothing bound yet": "尚未关联任何内容",
    "Unnamed thread": "未命名线索",
    "Could not read your history: %@": "无法读取你的历史记录：%@",
    "Dropped %@ · ⌘Z puts it back": "已移除 %@ · 按 ⌘Z 撤销",
    "Could not drop it: %@": "无法移除：%@",
    "Put %@ back": "已放回 %@",
    "Could not put it back: %@": "无法放回：%@",
    "Splitting needs the models, which are not set up": "拆分需要模型，但尚未设置",
    "Splitting %@…": "正在拆分 %@…",
    "It no longer looks like two pieces of work": "它看起来已不再是两件不同的工作",
    "Split %ld activities into a thread of their own": "已将 %ld 个活动拆分为一条独立的线索",
    "Could not split it: %@": "无法拆分：%@",

    // MARK: Day, timeline and threads
    "Latest screens": "最近的屏幕",
    "Nothing captured yet today": "今天还没有截取任何内容",
    "Nothing was captured on this day": "这一天没有截取任何内容",
    "Screens are captured while you work; the first ones show here within a minute or two.": "工作时会自动截取屏幕，一两分钟内就会在这里显示第一批。",
    "Pick another day with the arrows or the date above.": "用上方的箭头或日期选择其他日期。",
    "%d screens captured, not sorted into activities yet.": "已截取 %d 个屏幕，尚未整理成活动。",
    "%d screens captured so far, not sorted into activities yet.": "目前已截取 %d 个屏幕，尚未整理成活动。",
    "Screencap sorts them into activities and threads in the background; they appear here as it finishes.":
      "Screencap 会在后台把它们整理成活动和线索，完成后会显示在这里。",
    "Until then, here is what was on screen, by app and site.": "在此之前，这里按应用和网站列出屏幕上出现过的内容。",
    "Shown by app and site until then.": "在此之前按应用和网站显示。",
    "Not sorted yet": "尚未整理",
    "%d screen": "%d 个屏幕",
    "%d screens": "%d 个屏幕",
    "Show the screen's text": "显示屏幕文字",
    "Threads": "线索",
    "%d threads active in the week to %@ · ranked by time": "截至 %2$@ 的一周内有 %1$d 条活跃线索 · 按时长排序",
    "No threads yet": "还没有线索",
    "Threads are the projects and pastimes you come back to. They form once captured screens are sorted into activities.":
      "线索是你反复回到的项目和爱好。截取的屏幕整理成活动后，线索就会形成。",
    "Where the time went on %@, by app and site": "%@ 的时间分布（按应用和网站）",

    // MARK: Main window (keys ready for the views that still write English literals)
    "Day": "日视图",
    "Timeline": "时间线",
    "Canvas": "画布",
    "All threads": "所有线索",
    "Previous day": "前一天",
    "Next day": "后一天",
    "Previous day  ⌘[": "前一天  ⌘[",
    "Next day  ⌘]": "后一天  ⌘]",
    "Pick a day  ⌘D": "选择日期  ⌘D",
    "Find on this day": "在这一天中查找",
    "All days": "所有日期",
    "The day so far": "今天到目前为止",
    "A quiet day": "平静的一天",
    "Zoom": "缩放",
    "Hours": "小时",
    "Minutes": "分钟",
    "Columns": "列",
    "Join gaps under": "合并短于此时长的间隔",
    "Off": "关闭",
    "Rename thread": "重命名线索",
    "Name": "名称",
    "Rename": "重命名",
    "Rename…": "重命名…",
    "Cancel": "取消",
    "All": "全部",
    "Merge into": "合并到",
    "Category": "类别",
    "Nothing on screen matched “%@”.": "屏幕内容中没有与“%@”匹配的项。",
    "%ld moments · newest first": "%ld 个时刻 · 最新的在前",
    "Delete this activity?": "删除此活动？",
    "Delete %ld captures": "删除 %ld 条截屏记录",
    "%ld captures": "%ld 条截屏记录",
    "Its screenshots and text are removed from this Mac and from the backup.": "它的截图和文字将从这台 Mac 和备份中删除。",
    "Thread": "线索",
    "New thread": "新建线索",
    "Move…": "移动…",
    "Available once the activity is described": "活动描述生成后可用",
    "Move to another thread": "移到另一条线索",
    "Apps and sites": "应用和网站",
    "Split here": "从这里拆分",
    "End the activity before the selected screenshot": "在所选截图之前结束此活动",
    "Not this thread": "不属于这条线索",
    "Delete": "删除",
    "Expand  Space": "展开  空格",
    "Open %@": "打开 %@",
    "Open this page": "打开此页面",
    "Toggle screen text": "切换屏幕文字",
    "Close  Esc": "关闭  Esc",
    "Screen": "屏幕",
    "%@ this month": "本月 %@",
    "Away %@": "离开 %@",
    "Everything else": "其他",
    "Finding its thread…": "正在查找所属线索…",
    "No thread": "无线索",
    "Also %@": "另有 %@",
    "Earlier days  T": "更早的日子  T",
    "Zoom out  −": "缩小  −",
    "Whole day  0": "整天  0",
    "Zoom in  +": "放大  +",
    "Show in Day": "在日视图中显示",
    "%ld of %ld": "第 %ld 个，共 %ld 个",

    // MARK: Screen text (text-only mode)
    "Text": "文字",
    "Text only": "仅文字",
    "Text on screen": "屏幕文字",
    "No screen text": "没有屏幕文字",
    "No screen text captured.": "未识别到屏幕文字。",
    "No screenshot kept": "未保留截图",
    "No text was read from this screen": "未从此屏幕识别到文字",
    "This day could not be read": "无法读取这一天",

    // MARK: Menu bar: forget and leave out
    "Paused by an agent until %@": "已被 AI 代理暂停至 %@",
    "Paused until %@": "已暂停至 %@",
    "Forget Recent History": "忘记最近的记录",
    "Last 10 minutes": "最近 10 分钟",
    "Last hour": "最近 1 小时",
    "All of today": "今天全部",
    "Forget the last 10 minutes?": "忘记最近 10 分钟的记录？",
    "Forget the last hour?": "忘记最近 1 小时的记录？",
    "Forget everything from today?": "忘记今天的全部记录？",
    "Today's Apps": "今天的应用",
    "%1$@ (%2$ld screens)": "%1$@（%2$ld 张截图）",
    "Forget %@ from today…": "忘记今天的 %@…",
    "Forget %@ from today?": "忘记今天的 %@？",
    "%@ is not captured": "%@ 不会被截取",
    "Don't capture %@…": "不再截取 %@…",
    "This deletes %ld screenshots and their text from this Mac and from the backup, with the activities made only from them.":
      "这会从这台 Mac 和备份中删除 %ld 张截图及其文字，以及仅由它们组成的活动。",
    "It also deletes %1$ld hour summaries and %2$ld day summaries written about them.":
      "同时删除与之相关的 %1$ld 条小时摘要和 %2$ld 条日摘要。",
    "This deletes %1$ld hour summaries and %2$ld day summaries of this time from this Mac and from the backup.":
      "这会从这台 Mac 和备份中删除这段时间的 %1$ld 条小时摘要和 %2$ld 条日摘要。",
    "It cannot be undone.": "此操作无法撤销。",
    "Forget": "忘记",
    "Could not forget: %@": "无法忘记：%@",
    "Stop capturing %@?": "不再截取 %@？",
    "Screencap will leave %@ out of every screenshot from now on. What was already captured stays until you forget it. You can change this in Settings.":
      "从现在起，Screencap 会在每张截图中略去 %@。已截取的内容会保留，直到你将其忘记。你可以在设置中更改。",
    "Don't Capture": "不再截取",

    // MARK: Settings: Agents (pause and resume)
    "Let agents pause capture": "允许代理暂停截屏",
    "Agents can pause Screencap for up to a day when you ask them, and resume a pause they set. They can never end a pause you set yourself.":
      "在你要求时，代理可以暂停 Screencap 最多一天，并恢复由它们设置的暂停。你自己设置的暂停，它们无法结束。",
      "Show all text": "显示全部文字",
    "Find in text": "在文字中查找",
    "%ld of %ld lines": "%ld / %ld 行",
    "No line contains this text.": "没有包含此内容的行。",
    "Reading the screen's text…": "正在读取屏幕文字…",
    "The screen's text could not be read.": "无法读取此屏幕的文字。",
    "The screen's text could not be read, and no screenshot was kept to read it again.": "无法读取此屏幕的文字，且未保留截图，无法重新读取。",
    "Try again": "重试",
    "This screen's text wasn't read: it barely changed from the screen before.": "此屏幕与上一屏几乎没有变化，因此未读取文字。",
    "This screen's text wasn't read because it barely changed; showing the text read at %@.": "此屏幕几乎没有变化，因此未读取文字；显示 %@ 读取的文字。",
    "This capture is no longer stored.": "此截图已不再保存。",
    "provisional": "暂定",
    "the app": "该应用",

    // MARK: Privacy: sites, kept-out captures, the app's own text
    "Exclude a site": "排除一个网站",
    "Nothing is captured while one of these sites, or a subdomain of it, is the page in front. The browser is still captured on other sites.":
      "当这些网站（或其子域名）是最前面的页面时，不截取任何内容。浏览器在其他网站上照常截取。",
    "Kept out today": "今天未截取",
    "Captures left out on purpose: an excluded app or site, a private window, a password field or prompt, or a pause.":
      "被有意略过的截取：排除的应用或网站、隐私窗口、密码输入框或密码提示，以及暂停期间。",
    "None": "无",
    "Paused": "已暂停",
    "Excluded app": "排除的应用",
    "Excluded site": "排除的网站",
    "Password page": "密码页面",
    "Private window": "隐私窗口",
    "Password field": "密码输入框",
    "Password prompt": "密码或触控 ID 提示",
    "Kept Out Today (%ld)": "今天未截取（%ld）",
    "Screencap will capture nothing while %@ or one of its subdomains is the page in front. What was already captured stays until you forget it. You can change this in Settings.":
      "当 %@ 或其子域名是最前面的页面时，Screencap 不会截取任何内容。已截取的内容会保留，直到你将其忘记。你可以在设置中更改。",
    "Text from the app itself.": "文字来自应用本身。",
    "Text from the app itself. The screenshot's text is still being read.": "文字来自应用本身。截图中的文字仍在读取。",
    "Text from the app itself, then %ld more lines read from the screenshot.":
      "文字来自应用本身，另有 %ld 行从截图中读取。",
    "Work": "工作",
    "Study": "学习",
    "Leisure": "休闲",
    "Chores": "事务",
    "Social": "社交",
    "Unknown": "未分类",
    "This screen's text could not be read; showing the same window's text read at %@.": "无法读取此屏幕的文字；以下是同一窗口在 %@ 读取的文字。",
]
}
