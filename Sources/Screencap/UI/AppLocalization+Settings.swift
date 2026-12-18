extension L10n {
  /// Simplified Chinese for the settings window: tab names, the General, Capture and Privacy panes, the gear button. Merged over the base table in `AppLocalization.swift`.
  static let zhHansSettings: [String: String] = [
    // MARK: Tabs and the gear
    "General": "通用",
    "Capture": "截屏",
    "Privacy": "隐私",
    "Storage": "存储",
    "Models": "模型",
    "AI Agents": "AI 代理",
    "Resume": "继续工作",
    "Backup": "备份",
    "Settings  ⌘,": "设置  ⌘,",

    // MARK: General
    "Each site's icon is fetched once from the site itself, so that site sees one request from your Mac. Off shows the browser's icon.":
      "每个网站的图标只从这个网站下载一次，所以它会收到你这台 Mac 发出的一次请求。关掉后显示浏览器的图标。",
    "Startup": "启动",
    "Screencap opens in the menu bar when you log in to this Mac, and starts capturing.":
      "登录这台 Mac 后，Screencap 会自动出现在菜单栏并开始截屏。",

    // MARK: Capture
    "When to capture": "什么时候截屏",
    "Maximum time between captures when the screen and input are quiet. Activity changes still capture sooner.":
      "屏幕没有变化、你也没在操作时，最多隔这么久截一张。一有操作或画面变化，会提前截。",

    // MARK: Privacy
    "Never captured": "永远不截",
    "Password managers and their web vaults, password pages, private browser windows, password fields, the locked screen and Screencap's own windows.":
      "密码管理器和它们的网页版密码库、网站的密码页面、浏览器的隐私窗口、密码输入框、锁屏期间，以及 Screencap 自己的窗口。",
    "Apps to skip": "不截的应用",
    "Exclude an app": "选择应用",
    "Nothing is captured while one of these apps is in front, and its windows are left out of other screenshots.":
      "这些应用在最前面时不截屏；截别的画面时，也会把它们的窗口去掉。",
    "Screencap knows the common password managers. If yours is missing, add it here.":
      "常见的密码管理器 Screencap 都认得。你用的如果不在其中，在这里加上。",
    "Sites to skip": "不截的网站",
    "Exclude a site": "输入网站",
    "Nothing is captured while one of these sites, or a subdomain of it, is the page in front. The browser is still captured on other sites.":
      "最前面的页面是这些网站（包括它们的子域名）时不截屏；浏览器打开别的网站时照常截。",
  ]
}
