# Screencap — project context

Screencap is a lightweight, native activity memory for Apple Silicon Macs on macOS 26 or later. It runs in the menu bar, takes a screenshot whenever the screen settles, reads the text on it on the Mac, and sorts the day into threads of work. People use it to find anything they saw, to look back on a day, and to jump back into work they left; their AI agents (Claude Code, Claude Desktop, Cursor, Codex) can read the same history. It is open source under the MIT License.

## Core features

- **Smart capture** [dwell capture]: a screenshot after 10 s on a page, after the screen settles following a click, scroll or typing, and at least once a minute; repeats of the previous screenshot are dropped. Each capture keeps its app, window title and page address.
- **Screen text**: on-device text recognition (OCR) reads every screenshot; for apps that expose it (including Electron apps), the app's own accessibility text is read first and OCR fills in the rest. Search works offline.
- **Search**: finds moments by any word that was on screen, from the window's search box or the menu-bar panel, with the words marked on the screenshot.
- **Day** (日视图): a headline for the day, one strip coloured by thread to skim what was on screen at any point, and each thread's key moments.
- **Timeline** (时间线) [ParallelTimeline]: one column per thread, time running down, so parallel work sits side by side.
- **Canvas** (画布): the day as a map; each thread gets room by time spent, with one picture per thing done there (a channel, a document, a conversation). Supports skimming, zooming into a thread, finding, and stacking earlier days. Before anything is sorted, a day reads as stretches of time in one app or site.
- **Threads** (线索): every thread of the past week with cover, time and time of day; rename or merge from the right-click menu; a thread's page lists its moments day by day.
- **Moment inspector**: a moment's screenshots, screen text and page or app; reopen it, move it to another thread ("Not this thread") or delete it.
- **Resume** (继续工作) [resume palette]: ⌥Space (or ⌥⌘R) opens a palette of threads; Return brings back the thread's places — browser tabs in Dia, Chrome and Safari, the Claude Code session, other apps' windows — without moving windows. Tab lists the places, a place can be dropped or restored, and a thread holding two pieces of work can be split.
- **Menu-bar panel** [panel]: ⌥⌘S or a click shows today's strip and threads and starts a search; right-click pauses capture (30 min, 1 hour, until tomorrow), captures now, or opens Settings.
- **Agents** (AI 代理): a built-in, local MCP server lets connected agents look up the history (status, now, day, periods, threads, thread, activity, search, screenshot) and, if allowed, pause and resume capture. Settings connects an agent in one click, has a setup guide with ready-to-copy setups for Claude Code, Claude Desktop, Cursor, Codex, VS Code, Windsurf and any other MCP client, and shows which agent read what. Prompts for a standup, a day recap and picking up a topic come with it.
- **Backup** (备份): optional copy of screenshots and history to the person's own S3-compatible bucket (S3, R2, B2) or a WebDAV folder (Nextcloud, Synology, Jianguoyun), encrypted on the Mac, with a recovery key for restoring onto another Mac.
- **Storage** (存储) [retention]: how long screenshots (14 days by default; past that the picture goes and the screen text stays searchable), screen text (14 days; past that the whole capture goes) and hour and day summaries stay on the Mac; deleted about once an hour, activities and threads always kept.
- **Settings** (设置): a window with native toolbar tabs — General, Capture, Privacy, Storage, Models, AI Agents, Resume, Backup — opened from the gear right of the main window's search box, the menu-bar menu or ⌘,.
- **Smaller areas**: Settings for excluded apps and sites, text-only mode, site icons, appearance, language (English or Simplified Chinese), open at login and updates; onboarding for permissions and optional model setup; automatic signed updates installed when the screen locks.

## Main parts

- **Capture**: decides when to take a screenshot, skips what must not be captured, masks secrets, stores the frame and its context, and hands it to the OCR helper (a separate process).
- **Store**: one local database with full-text search, the frames and thumbnails; an hourly pass deletes screenshots, captures and summaries past their Storage settings while activities and threads stay.
- **Understanding** [understanding engine]: asks small questions about captures — does a new activity start here, which thread is this, caption and title, thread names and merges, the day's headline. Boundaries, joins, threads, categories and merges are always decided by on-device rule-based models; captions, titles, thread names, the headline and hourly and daily summaries are written by the model the person configures (OpenAI Chat Completions or Responses, Anthropic Messages, Google Gemini, any base URL including local), otherwise by rules, so adding or removing the model takes effect on the next pass. People's corrections (rename, merge, move, split) feed back into it.
- **Pages**: Day, Timeline, Canvas and Threads in the main window, the menu-bar panel and the Resume palette, all reading the store.
- **Resume**: records how long each place (tab, Claude session, window) was on screen per thread [bindings], ranks them, and a driver per app brings them back.
- **Agent server** [MCP server]: the same app binary run as a stdio server over a read-only view of the store, gated by the agent switches in Settings.
- **Backup**: seals files on the Mac and uploads them through an outbox to an S3-compatible bucket or a WebDAV folder; restore rebuilds a store from either.
- **Command-line modes**: the app binary also runs headless capture, offline understanding, replay, probes that drive real UI offscreen, snapshots of every page, demo stores, backup and restore, for checks and maintenance.

## Names

- **Capture**: one screenshot with its app, window, page and screen text. **Frame**: the stored image.
- **Moment** [activity]: one stretch of work on one thing, with a title and a one-line caption.
- **Thread** (线索): a piece of work, chore or pastime the person returns to across days; has a name, description and category (Work, Study, Leisure, Chores, Social, Unknown).
- **Headline**: the few words summing up a day.
- **Place** [binding / Thing]: a tab, Claude Code session or window Resume can bring back for a thread.
- **Understanding / sorting the day**: grouping captures into moments and threads. **Decision models** [deciders] answer yes/no and choice questions, on the Mac; the **writer model** writes captions and names, and is the custom model when one is configured.
- **Agent access**, **screenshot access** and **capture control**: three separate agent switches in Settings.
- **Text-only mode** (纯文本模式): no screenshots sent to models, and each screenshot deleted once its text is read.

## Decisions

- History stays on the Mac and only what sorting the day needs is sent, to the model host the person configured, and only when a model is configured: the record can hold messages, documents and accounts.
- Sorting is decided by on-device rules and the model only writes text, once per hour: Standard costs about 95k input tokens a day, around $0.02 at $0.10 per million.
- Capture when the screen settles, drop repeats: under 1% of one CPU core, about 30 MB of memory and about 100 MB of disk for a 10-hour day.
- Text recognition runs on-device: search works offline and needs no key.
- Without a configured model the app still captures, searches and sorts the day with on-device models: a model is optional.
- Password managers and their vaults, browser password pages, excluded apps, private browser windows, secure input, a locked Mac and Screencap's own windows are never captured; only the time and reason are kept.
- Keys, tokens, private keys and card numbers are masked before text is stored, and a screenshot whose text held one is never sent to a model: secrets must not leave the Mac.
- Model-written captions and thread names are one line of at most 280 characters: a page cannot plant a long instruction that is sent again for weeks.
- Agents can only read (plus pause/resume when allowed); all agent switches start off, and captured text is treated as quoted data, never as instructions: screen text can carry prompt injection.
- An agent-set pause ends on its own within a day: an agent cannot stop capture indefinitely.
- A screenshot is never kept longer than its screen text, and one whose text has not been read yet is never deleted: a capture's text is what search and agents read, and deleting its row deletes the picture too.
- Backup is encrypted on the Mac with AES-256-GCM into a bucket or WebDAV folder the person owns, and only the recovery key can read it.
- Releases are signed with a Developer ID, notarized and hardened; updates install only when signed by the project's key and the same Developer ID.
- Firefox tabs are not selected by Resume: Firefox cannot be scripted, so it only comes forward.

## Non-goals

- No analytics or crash reporting; the only connections are the model host the person configured, the backup bucket or WebDAV server, site icons and the daily update feed.
- Screencap does not encrypt its local data itself; it relies on FileVault.
- No support for Intel Macs or macOS before 26.
- Agents cannot change the history.
- Resume does not rearrange or move windows.

## How work is checked

- Automated tests cover capture and duplicate dropping, the privacy gate (password managers, private windows, secure input), secret masking, accessibility and Electron text, OCR, search, the store and deletion, understanding and corrections, on-device models, the timeline, Canvas grouping and capture stretches, Resume, backup and restore (S3 and WebDAV), retention of screenshots and screen text, the agent server and its tools (including text-only mode and status), the agent setup snippets, and settings.
- The verification run builds the debug app and OCR helper, runs the tests, then builds for release, because the release build reports concurrency errors the debug build lets through.
- Probes drive the real Canvas and Resume palette offscreen and report misbehaviour; a check script drives the agent server through every tool.
- Tests and examples use invented names, pages, screen text and window titles; real captures, history, logs and keys stay out of the repository. README screenshots come from a made-up day on public web pages.
- One problem per pull request; a bug fix comes with a test that reproduces it where possible.
