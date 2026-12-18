import Foundation

/// What one capture was about, read from its app, window title and page address alone: the on-device models' view
/// of a capture. Every field is derived by fixed rules, so the same capture always reads the same way.
struct LocalPlace: Sendable, Hashable {
  enum Kind: Sendable, Hashable {
    case browser, editor, terminal, chat, ai, mail, settings, document, media, other
  }

  var kind: Kind
  /// The app's bundle id, lowercased, or its name when the bundle id is missing.
  var bundle: String
  /// The app's name as the person sees it.
  var app: String
  /// A browser page's site, lowercased: its registrable domain, or the site name its title ends with.
  var site: String?
  /// The site's name for display.
  var siteName: String?
  /// The project or repository worked on: an editor's workspace, a GitHub repository, a terminal's folder.
  var project: String?
  /// `project` is only the start of a name the window title cut short.
  var projectIsPrefix = false
  /// The page, document, file or conversation: the first part of the window title.
  var topic: String?
  /// Passed through on the way to something else, or the app's own window: never starts an activity.
  var isNeutral = false
  var category: ActivityCategory = .unknown

  // MARK: - Keys

  /// A page in a browser, whatever its kind (a site the tables call media or an AI assistant included).
  var isPage: Bool { LocalPlace.kind(bundle: bundle) == .browser }

  /// What has to change for a new activity: the project when there is one, else the site, the document, or the app.
  var scope: String? {
    if let project { return "project:" + project.lowercased() }
    switch kind {
    case .browser, .ai: return site.map { "site:" + $0 }
    case .document: return topic.map { "doc:" + bundle + ":" + $0.lowercased() }
    default: return nil
    }
  }

  /// The thread an activity at this place belongs to.
  var threadKey: String {
    if let project { return "project:" + project.lowercased() }
    if let site, kind == .browser || kind == .ai || kind == .media { return "site:" + site }
    if kind == .document, let topic { return "doc:" + bundle + ":" + topic.lowercased() }
    return "app:" + bundle
  }

  /// High-confidence task keys (`project:` and `doc:`) that identify one concrete project or document.
  /// Only these keys are persisted into `placeKeys` and allowed to trigger deterministic cross-thread merges.
  static func isHighConfidenceTaskKey(_ key: String) -> Bool {
    if key.hasPrefix("project:") { return key.count > 8 }
    if key.hasPrefix("doc:") { return key.count > 4 }
    return false
  }

  /// Whether a `threadKey` can serve as a local fallback hint when assigning a single activity to a thread.
  /// Generic multi-purpose container apps (browsers, editors, terminals, AI assistants, mail, settings, office suites)
  /// are excluded; cross-thread merging is stricter and only uses `isHighConfidenceTaskKey`.
  static func isSpecificThreadKey(_ key: String) -> Bool {
    if isHighConfidenceTaskKey(key) { return true }
    if key.hasPrefix("site:") { return key.count > 5 }
    guard key.hasPrefix("app:") else { return false }
    let bundle = String(key.dropFirst(4))
    guard !bundle.isEmpty else { return false }
    let kind = Self.kind(bundle: bundle)
    return kind != .browser && kind != .editor && kind != .terminal
      && kind != .ai && kind != .mail && kind != .settings && kind != .document
  }

  /// Whether two captures belong to the same piece of work: the same project in any app, or the same app with no
  /// sign of a different site, document or project. A capture that says less than the other (an editor's start
  /// window, a chat app's list) goes with it.
  func continues(_ other: LocalPlace) -> Bool {
    if let a = project, let b = other.project {
      return Self.sameName(a, prefix: projectIsPrefix, b, prefix: other.projectIsPrefix)
    }
    if let a = site, let b = other.site, a == b { return true }
    if let a = siteName?.lowercased(), let b = other.siteName?.lowercased(), a == b { return true }
    // Two different sites are two places even in one browser, whatever kind of page each is (X read as media, a
    // chat assistant's site, an ordinary page).
    if site != nil, other.site != nil, isPage, other.isPage { return false }
    guard bundle == other.bundle else { return false }
    switch kind {
    case .browser:
      // A page with no site in its address or title says nothing against continuing.
      return site == nil || other.site == nil
    case .document:
      return topic == nil || other.topic == nil || topic?.lowercased() == other.topic?.lowercased()
    default:
      return true
    }
  }

  static func sameName(_ a: String, prefix aIsPrefix: Bool, _ b: String, prefix bIsPrefix: Bool) -> Bool {
    let (x, y) = (a.lowercased(), b.lowercased())
    if x == y { return true }
    if aIsPrefix, y.hasPrefix(x) { return true }
    if bIsPrefix, x.hasPrefix(y) { return true }
    return false
  }

  // MARK: - Reading a capture

  init(_ context: ForegroundContext) {
    let bundleID = context.bundleID ?? ""
    let appName = context.appName.map { $0.trimmingCharacters(in: .whitespaces) }.flatMap { $0.isEmpty ? nil : $0 }
    bundle = (bundleID.isEmpty ? appName ?? "" : bundleID).lowercased()
    app = appName ?? (bundleID.isEmpty ? "?" : bundleID)
    kind = Self.kind(bundle: bundle)
    let rawTitle = ForegroundContext.stableTitle(context.windowTitle)
      .replacingOccurrences(of: "\n", with: " ")
      .trimmingCharacters(in: .whitespaces)
    var title = Self.strip(rawTitle, appNames: [app] + Self.browserNames + Self.editorNames)
    title = title.replacingOccurrences(of: #"^[●•*]\s*"#, with: "", options: .regularExpression)

    if bundle == Moments.ownBundleID || Self.neutralBundles.contains(bundle) || bundle.isEmpty { isNeutral = true }
    if let host = context.urlHost?.lowercased(), !host.isEmpty, kind == .browser || kind == .ai || kind == .other {
      readPage(host: host, path: context.urlPath ?? "", title: title)
    } else if kind == .browser {
      readPage(host: nil, path: "", title: title)
    } else {
      readWindow(title: title)
    }
    if category == .unknown { category = Self.category(of: kind, bundle: bundle) }
  }

  private mutating func readPage(host: String?, path: String, title: String) {
    // A page still loading shows its address as its title.
    if host == nil, let match = title.firstMatch(of: /^(?:https?:\/\/)?([a-z0-9-]+(?:\.[a-z0-9-]+)+)(\/[^\s?#]*)?/) {
      readPage(host: String(match.output.1), path: match.output.2.map(String.init) ?? "/", title: "")
      isNeutral = false
      return
    }
    let segments = Self.segments(title)
    if title.isEmpty || Self.blankTitles.contains(title.lowercased()) { isNeutral = true }
    if let host {
      if !host.contains(".") && !host.contains(":") && host != "localhost" {
        // edge://settings, chrome://extensions: the browser's own pages.
        isNeutral = true
        return
      }
      let domain = Self.registrableDomain(host)
      site = domain
      siteName = Self.knownSites[domain] ?? (segments.count >= 2 ? segments.last : nil) ?? domain
      // A server reached by its address (`43.135.87.151`, `localhost:3000`) is better known by its page's name.
      if Self.isAddress(domain), let named = segments.last, named.contains(where: \.isLetter) { siteName = named }
      if Self.isSearch(host: host, path: path) { isNeutral = true }
      if domain == "github.com" || domain == "gitlab.com" {
        let parts = path.split(separator: "/").map(String.init)
        if parts.count >= 2, !Self.reservedCodePaths.contains(parts[0].lowercased()) { project = parts[1] }
      }
      if Self.aiSites.contains(domain) || Self.aiSites.contains(host) { kind = .ai }
      if Self.leisureSites.contains(domain) { category = .leisure; kind = .media }
      if Self.choreSites.contains(domain) { category = .chores }
      if Self.workSites.contains(domain) || Self.isAddress(host) { category = .work }
      if project != nil { topic = nil }
    } else if segments.count >= 2 {
      siteName = segments.last
      site = segments.last?.lowercased()
    }
    if Self.searchTitle(title) { isNeutral = true }
    // A GitHub page's title reads `owner/repo: description` even when the address is not known.
    if project == nil, let match = title.firstMatch(of: /^([\w.-]+)\/([\w.-]+)(?::|$| · )/) {
      project = String(match.output.2)
      site = site ?? "github.com"
      siteName = siteName ?? "GitHub"
      category = .work
    }
    // An AI assistant named where the site goes, such as `千问-阿里 AI 助手` or `New chat - ChatGPT`.
    if !isNeutral, let assistant = Self.assistant(in: segments.count >= 2 ? segments.last! : title) {
      kind = .ai
      siteName = assistant
      site = assistant.lowercased()
      // A one-part title such as `千问-阿里 AI 助手` names the assistant, not a conversation.
      if segments.count < 2 { return }
    }
    if project != nil, site == "github.com" || site == "gitlab.com" { return }
    topic = Self.topic(segments.first, excluding: [siteName, app])
    // With no address and a one-part title, the title is all there is to tell sites apart.
    if host == nil, site == nil, let topic {
      site = topic.lowercased()
      siteName = topic
      self.topic = nil
    }
  }

  private mutating func readWindow(title: String) {
    let segments = Self.segments(title)
    switch kind {
    case .editor:
      let projectFirst = bundle == "com.apple.dt.xcode" || bundle.hasPrefix("com.jetbrains.") || bundle.hasPrefix("com.google.android.studio")
      if segments.count >= 2 {
        let (projectPart, topicPart) = projectFirst ? (segments.first!, segments.last!) : (segments.last!, segments.first!)
        setProject(projectPart)
        topic = Self.topic(topicPart, excluding: [app])
      } else if let only = segments.first {
        topic = Self.topic(only, excluding: [app])
      }
    case .terminal:
      if let path = title.firstMatch(of: /(?:~|\/)[^\s:]*/).map({ String($0.output) }) {
        let last = path.split(separator: "/").last.map(String.init)
        if let last, last != "~", !last.isEmpty { project = last }
      }
      if project == nil, segments.count >= 2, !segments[0].contains(" ") { project = segments[0] }
      topic = Self.firstTopic(segments, excluding: [app, project])
    case .document:
      topic = Self.topic(segments.first.map(Self.stem), excluding: [app])
      if bundle == "md.obsidian", segments.count >= 2 { project = segments[1] }
    case .chat, .ai, .settings, .mail, .media, .other, .browser:
      topic = Self.firstTopic(segments, excluding: [app])
      if kind == .chat, let topic, topic.range(of: #"^\S+ @ \S+$"#, options: .regularExpression) != nil
        || topic.lowercased().hasPrefix(app.lowercased() + " @")
      {
        self.topic = nil
      }
    }
    if kind == .ai, let assistant = Self.assistant(in: app) { siteName = assistant }
  }

  /// A project from a title segment. A name the title cut short (`scr...`) only matches names it starts; a cut after
  /// a space (`screencap ...`) kept its whole first word; a cut phrase (`Outside of ...`) names no project.
  private mutating func setProject(_ raw: String) {
    var text = raw.trimmingCharacters(in: .whitespaces)
    var cut = false
    var cutAfterSpace = false
    for ellipsis in ["...", "…"] where text.hasSuffix(ellipsis) {
      text.removeLast(ellipsis.count)
      cut = true
      cutAfterSpace = text.hasSuffix(" ")
      text = text.trimmingCharacters(in: .whitespaces)
    }
    guard !text.isEmpty, text.lowercased() != app.lowercased() else { return }
    if cut {
      guard !text.contains(" ") else { return }
      if cutAfterSpace {
        project = text
      } else if text.count >= 3 {
        project = text
        projectIsPrefix = true
      }
      return
    }
    guard text.count <= 60 else { return }
    project = text
  }

  // MARK: - Tables

  static func kind(bundle: String) -> Kind {
    if browserBundles.contains(where: { bundle.hasPrefix($0) }) { return .browser }
    if editorBundles.contains(where: { bundle.hasPrefix($0) }) { return .editor }
    if terminalBundles.contains(where: { bundle.hasPrefix($0) }) { return .terminal }
    if chatBundles.contains(where: { bundle.contains($0) }) || workChatBundles.contains(where: { bundle.contains($0) }) { return .chat }
    if aiBundles.contains(where: { bundle.hasPrefix($0) }) { return .ai }
    if mailBundles.contains(where: { bundle.hasPrefix($0) }) { return .mail }
    if bundle == "com.apple.systempreferences" || bundle == "com.apple.settings" { return .settings }
    if documentBundles.contains(where: { bundle.hasPrefix($0) }) { return .document }
    if mediaBundles.contains(where: { bundle.hasPrefix($0) }) { return .media }
    return .other
  }

  static func category(of kind: Kind, bundle: String) -> ActivityCategory {
    switch kind {
    case .editor, .terminal, .ai, .document: return .work
    case .chat: return workChatBundles.contains(where: { bundle.contains($0) }) ? .work : .social
    case .mail: return .work
    case .settings: return .chores
    case .media: return .leisure
    case .browser, .other: return .unknown
    }
  }

  static let browserBundles = [
    "com.microsoft.edgemac", "com.google.chrome", "com.apple.safari", "com.apple.safaritechnologypreview", "org.mozilla.firefox",
    "company.thebrowser.", "com.brave.browser", "com.operasoftware.opera", "com.vivaldi.vivaldi", "org.chromium.chromium",
    "ai.perplexity.comet", "com.openai.atlas", "app.zen-browser", "com.kagi.kagimacos", "com.sigmaos.sigmaos",
  ]
  static let browserNames = [
    "Microsoft Edge", "Google Chrome", "Chrome", "Safari", "Mozilla Firefox", "Firefox", "Arc", "Dia", "Brave", "Opera",
    "Vivaldi", "Chromium", "Comet", "ChatGPT Atlas", "Zen Browser", "Orion",
  ]
  static let editorNames = ["Visual Studio Code", "Cursor", "Antigravity", "Windsurf", "Xcode", "Zed", "Sublime Text", "Nova"]
  static let editorBundles = [
    "com.microsoft.vscode", "com.todesktop.230313mzl4w4u92", "com.google.antigravity", "com.apple.dt.xcode", "com.jetbrains.",
    "dev.zed.zed", "com.sublimetext.", "com.exafunction.windsurf", "com.panic.nova", "com.google.android.studio", "com.trae.",
    "com.kiro.", "com.visualstudio.code.oss", "com.vscodium",
  ]
  static let terminalBundles = [
    "com.apple.terminal", "com.googlecode.iterm2", "dev.warp.warp", "com.mitchellh.ghostty", "org.tabby", "net.kovidgoyal.kitty",
    "io.alacritty", "co.zeit.hyper", "com.github.wez.wezterm",
  ]
  static let chatBundles = [
    "com.tencent.qq", "com.tencent.xinwechat", "ru.keepcoder.telegram", "com.tdesktop.telegram", "net.whatsapp.whatsapp",
    "com.apple.mobilesms", "com.hnc.discord", "jp.naver.line", "com.facebook.archon", "org.whispersystems.signal",
  ]
  static let workChatBundles = [
    "com.tinyspeck.slackmacgap", "dingtalk", "com.electron.lark", "com.bytedance.lark", "com.microsoft.teams", "com.tencent.wework",
    "us.zoom.xos", "com.tencent.meeting", "feishu",
  ]
  static let aiBundles = [
    "com.anthropic.", "com.openai.chat", "com.google.geminimacos", "com.perplexity", "com.moonshot.kimi", "com.deepseek",
    "com.alibaba.qwen", "com.bytedance.doubao", "ai.x.grok",
  ]
  static let mailBundles = ["com.apple.mail", "com.microsoft.outlook", "com.readdle.smartemail", "com.superhuman", "com.google.gmail"]
  static let documentBundles = [
    "com.apple.preview", "com.apple.iwork.", "com.microsoft.word", "com.microsoft.excel", "com.microsoft.powerpoint",
    "com.apple.textedit", "abnerworks.typora", "md.obsidian", "notion.id", "com.figma.desktop", "com.kingsoft.wpsoffice",
    "com.adobe.acrobat", "com.adobe.reader", "net.shinyfrog.bear", "com.apple.notes",
  ]
  static let mediaBundles = [
    "com.spotify.client", "com.apple.music", "com.apple.tv", "com.colliderli.iina", "org.videolan.vlc", "com.apple.podcasts",
    "com.netease.163music", "tv.danmaku.bili", "com.valvesoftware.steam",
  ]
  /// Apps people pass through on the way to the work rather than work in.
  static let neutralBundles: Set<String> = [
    "com.apple.finder", "com.snipaste", "com.apple.screencaptureui", "com.apple.screenshot", "com.apple.spotlight",
    "com.apple.loginwindow", "com.apple.dock", "com.apple.controlcenter", "com.apple.notificationcenterui",
    "com.apple.systemuiserver", "com.apple.securityagent", "com.apple.coreservices.uiagent", "com.raycast.macos",
    "com.runningwithcrayons.alfred", "com.apple.launchpad.launcher", "com.apple.usernotificationcenter",
  ]
  static let blankTitles: Set<String> = [
    "新标签页", "新选项卡", "新建标签页", "无标题", "new tab", "untitled", "start page", "起始页", "about:blank", "favorites",
    "收藏夹",
  ]
  static let reservedCodePaths: Set<String> = [
    "settings", "notifications", "pulls", "issues", "explore", "marketplace", "orgs", "login", "search", "topics", "trending",
    "sponsors", "new", "codespaces", "features",
  ]
  static let knownSites: [String: String] = [
    "google.com": "Google", "github.com": "GitHub", "gitlab.com": "GitLab", "youtube.com": "YouTube", "bilibili.com": "哔哩哔哩",
    "x.com": "X", "twitter.com": "X", "reddit.com": "Reddit", "notion.so": "Notion", "figma.com": "Figma", "apple.com": "Apple",
    "openrouter.ai": "OpenRouter", "stackoverflow.com": "Stack Overflow", "wikipedia.org": "Wikipedia", "zhihu.com": "知乎",
    "weibo.com": "微博", "taobao.com": "淘宝", "tmall.com": "天猫", "jd.com": "京东", "amazon.com": "Amazon", "netflix.com": "Netflix",
    "chatgpt.com": "ChatGPT", "claude.ai": "Claude", "douyin.com": "抖音", "xiaohongshu.com": "小红书", "linkedin.com": "LinkedIn",
  ]
  static let aiSites: Set<String> = [
    "chatgpt.com", "chat.openai.com", "claude.ai", "gemini.google.com", "qianwen.com", "tongyi.aliyun.com", "kimi.com",
    "kimi.moonshot.cn", "doubao.com", "chat.deepseek.com", "perplexity.ai", "grok.com", "poe.com", "aistudio.google.com",
  ]
  static let leisureSites: Set<String> = [
    "youtube.com", "bilibili.com", "netflix.com", "twitch.tv", "douyin.com", "iqiyi.com", "youku.com", "x.com", "twitter.com",
    "reddit.com", "weibo.com", "xiaohongshu.com", "instagram.com", "tiktok.com", "facebook.com", "steampowered.com",
  ]
  static let choreSites: Set<String> = [
    "taobao.com", "tmall.com", "jd.com", "amazon.com", "pinduoduo.com", "paypal.com", "alipay.com", "ctrip.com", "12306.cn",
    "meituan.com", "ele.me",
  ]
  static let workSites: Set<String> = [
    "github.com", "gitlab.com", "stackoverflow.com", "openrouter.ai", "vercel.com", "cloudflare.com", "atlassian.net",
    "linear.app", "notion.so", "figma.com", "aliyun.com", "localhost",
  ]
  static let assistants: [(String, String)] = [
    ("ChatGPT", "ChatGPT"), ("千问", "千问"), ("通义", "通义"), ("Qwen", "Qwen"), ("Gemini", "Gemini"), ("Kimi", "Kimi"),
    ("豆包", "豆包"), ("DeepSeek", "DeepSeek"), ("Perplexity", "Perplexity"), ("Claude", "Claude"), ("Grok", "Grok"),
    ("元宝", "元宝"), ("文心一言", "文心一言"),
  ]

  static func assistant(in text: String) -> String? {
    assistants.first { text.range(of: $0.0, options: .caseInsensitive) != nil }?.1
  }

  // MARK: - Text helpers

  static let separators = [" - ", " — ", " – ", " | ", " _ ", "｜"]

  /// The parts of a title, split at the usual separators, empty parts dropped.
  static func segments(_ title: String) -> [String] {
    var parts = [title]
    for separator in separators {
      parts = parts.flatMap { $0.components(separatedBy: separator) }
    }
    return parts.map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
  }

  /// The title without a trailing app or browser name (` - Microsoft Edge`, ` — Claude`).
  static func strip(_ title: String, appNames: [String]) -> String {
    var text = title
    var changed = true
    while changed {
      changed = false
      for name in appNames where !name.isEmpty {
        for separator in separators where text.hasSuffix(separator + name) {
          text.removeLast((separator + name).count)
          text = text.trimmingCharacters(in: .whitespaces)
          changed = true
        }
      }
    }
    return text
  }

  /// A topic worth naming: not the app or site again, not a counter or a bare symbol.
  static func topic(_ text: String?, excluding: [String?]) -> String? {
    guard var text = text?.trimmingCharacters(in: .whitespaces), !text.isEmpty else { return nil }
    for ellipsis in ["...", "…"] where text.hasSuffix(ellipsis) {
      text = String(text.dropLast(ellipsis.count)).trimmingCharacters(in: .whitespaces) + "…"
    }
    let lowered = text.lowercased()
    if excluding.contains(where: { $0?.lowercased() == lowered }) { return nil }
    if blankTitles.contains(lowered) { return nil }
    guard text.contains(where: { $0.isLetter }), text != "…" else { return nil }
    return text
  }

  static func firstTopic(_ segments: [String], excluding: [String?]) -> String? {
    segments.lazy.compactMap { topic($0, excluding: excluding) }.first
  }

  static func stem(_ name: String) -> String {
    guard let dot = name.lastIndex(of: "."), name.distance(from: dot, to: name.endIndex) <= 6, dot != name.startIndex else {
      return name
    }
    return String(name[..<dot])
  }

  static func registrableDomain(_ host: String) -> String {
    var host = host
    if let colon = host.lastIndex(of: ":"), !host.contains("[") { host = String(host[..<colon]) }
    if isAddress(host) { return host }
    let labels = host.split(separator: ".").map(String.init)
    guard labels.count > 2 else { return host.hasPrefix("www.") ? String(host.dropFirst(4)) : host }
    let secondLevel: Set<String> = ["com", "net", "org", "gov", "edu", "co", "ac"]
    if labels.last!.count == 2, secondLevel.contains(labels[labels.count - 2]) {
      return labels.suffix(3).joined(separator: ".")
    }
    return labels.suffix(2).joined(separator: ".")
  }

  static func isAddress(_ host: String) -> Bool {
    host == "localhost" || host.range(of: #"^\d{1,3}(\.\d{1,3}){3}(:\d+)?$"#, options: .regularExpression) != nil
  }

  static func isSearch(host: String, path: String) -> Bool {
    let domain = registrableDomain(host)
    if ["google.com", "bing.com", "duckduckgo.com"].contains(domain), path.hasPrefix("/search") { return true }
    if domain == "baidu.com", path == "/s" { return true }
    if domain == "sogou.com" || host == "search.yahoo.com" { return true }
    return false
  }

  static func searchTitle(_ title: String) -> Bool {
    let lowered = title.lowercased()
    return ["- google search", "- google 搜索", "_百度搜索", "- bing", "- 搜索", "at duckduckgo"].contains { lowered.hasSuffix($0) }
  }
}
