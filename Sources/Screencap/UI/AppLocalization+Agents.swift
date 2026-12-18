extension L10n {
  /// Simplified Chinese for the AI agents pane and its connection guide. Merged over the base table in `AppLocalization.swift`.
  static let zhHansAgents: [String: String] = [
    "Access": "访问权限",
    "Connect an agent": "连接代理",
    "Setup guide": "接入指引",
    "An agent such as Claude Code can look things up in your screen history when you ask it. It talks to Screencap through MCP, a standard way for AI apps to use other apps.":
      "像 Claude Code 这样的 AI 代理，可以在你提问时查你的屏幕历史。它们用 MCP 连接 Screencap，MCP 是 AI 应用调用其他应用的一种通用方式。",
    "1. Turn on “Let agents read my history” above.": "1. 打开上面的“允许代理读取我的历史记录”。",
    "2. Click Connect next to your agent, or copy the setup below for other apps.": "2. 点你所用代理旁边的“连接”；其他应用请复制下面的配置。",
    "3. Restart the agent app, then ask it something like “What did I work on yesterday afternoon?”":
      "3. 重启代理应用，然后问它一个问题，比如“我昨天下午做了什么？”",
    "Access is off right now, so agents get an error until you turn on “Let agents read my history”.":
      "访问权限现在是关着的。打开“允许代理读取我的历史记录”之前，代理来读都会报错。",
    "Set up by hand for": "手动配置",
    "Other apps": "其他应用",
    "Add this to %@, keeping what is already there.": "把它加到 %@ 里，原有的内容保留不动。",
    "Paste this into Terminal.": "粘贴到“终端”里运行。",
    "In the app's MCP settings, add a local (stdio) server with this command and argument.":
      "在该应用的 MCP 设置里添加一个本地（stdio）服务器，填入这里的命令和参数。",
    "To check it worked, the agent shows “Connected” above and what it reads appears under Recent reads. You can also run Screencap mcp status in Terminal.":
      "怎么确认连上了：上面这个代理显示“已连接”，它读过的内容会出现在“最近读取”里；也可以在终端运行 Screencap mcp status。",
  ]
}
