extension L10n {
  /// Simplified Chinese for the Storage pane: what is kept and for how long. Merged over the base table in `AppLocalization.swift`.
  static let zhHansRetention: [String: String] = [
    // MARK: Text-only mode
    "Text-only mode": "只保留文字",
    "Keep no screenshots": "不保留截图",
    "Each screenshot is deleted as soon as its text is read, and none is sent to a model. Search still finds what was on screen by its text.":
      "每张截图读完上面的文字就删掉，也不会发给任何模型。搜索还是能按文字找到当时屏幕上的内容。",

    // MARK: How long to keep
    "How long to keep": "保留多久",
    "Screenshots": "截图",
    "Screen text": "屏幕文字",
    "Hour summaries": "每小时摘要",
    "Day summaries": "每日摘要",
    "1 day": "1 天",
    "1 year": "1 年",
    "Older screenshots are deleted. Their screen text stays, so search still finds those moments; only the picture is gone.":
      "更早的截图会删掉。屏幕文字还在，搜索照样能找到那一刻，只是看不到图了。",
    "To keep screenshots longer, keep screen text longer first.": "想让截图多留几天，先把屏幕文字的保留时间调长。",
    "Changed to %@ along with screen text: a screenshot can't be kept longer than its text.":
      "已跟着屏幕文字改成 %@：截图不能比文字留得久。",
    "Text-only mode is on, so new screenshots are not kept. Ones saved earlier are deleted after %@.":
      "已打开“只保留文字”，新的截图不会存下来。之前存下的截图过了 %@ 就会删掉。",
    "Older captures are deleted for good: their screen text, screenshot and search entry. Activities and threads are always kept.":
      "更早的记录会彻底删掉，屏幕文字和截图都不留，搜索也找不到了。活动和线索会一直保留。",
    "Older summaries are deleted. Deleting screenshots or screen text never deletes a summary.":
      "超过时间的摘要会删掉。删截图和屏幕文字时，摘要不受影响。",
    "Screenshots take up": "截图目前占用",
    "Counting…": "正在计算…",
    "Screencap deletes about once an hour. Your backup's history follows within a week, but screenshots already uploaded stay in your storage.":
      "Screencap 大约每小时清理一次。备份里的历史记录会在一周内跟着去掉这些内容，但已经上传的截图文件会留在你的存储空间里。",
  ]
}
