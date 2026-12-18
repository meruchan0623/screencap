extension L10n {
  /// Simplified Chinese for the Backup pane and backup status. Merged over the base table in `AppLocalization.swift`,
  /// so a key here also rewords the base table's string.
  static let zhHansBackup: [String: String] = [
    // MARK: Where the backup goes
    "Back up to your own storage": "备份到你自己的存储空间",
    "Where to back up": "备份到",
    "Other S3-compatible": "其他 S3 兼容服务",
    "Everything is encrypted on this Mac before it is uploaded. The storage service sees only file names, which include dates, and each file's size and upload time.":
      "所有内容都先在这台 Mac 上加密再上传。存储服务只能看到文件名（里面有日期）、文件大小和上传时间。",

    // MARK: Connection details
    "Connection details": "连接信息",
    "WebDAV directory URL": "WebDAV 目录地址",
    "User name": "用户名",
    "App password": "应用密码",
    "Subfolder": "子文件夹",
    "Compatible with Jianguoyun, Nextcloud, AList / OpenList, NAS and other standard WebDAV servers (HTTPS for remote, HTTP allowed on this Mac). Leave Subfolder empty to save under Screencap/; missing folders are created automatically. App passwords are kept in this Mac's Keychain.":
      "兼容坚果云、Nextcloud、AList / OpenList、NAS 等标准 WebDAV 服务（公网强制 HTTPS，本机支持 HTTP）。子文件夹留空时默认保存到 Screencap/ 下，不存在时会自动创建。应用密码只存在这台 Mac 的钥匙串里。",
    "From the R2 overview page": "在 R2 概览页可以找到",
    "Endpoint": "服务地址",
    "Make the bucket in your provider's console first, then an access key that can read and write it. The secret is kept in this Mac's Keychain.":
      "先在服务商的控制台建好存储桶，再建一个能读写它的访问密钥。私有访问密钥只存在这台 Mac 的钥匙串里。",
    "Saved in the Keychain": "已存到钥匙串",
    "Not saved yet": "还没保存",
    "The Keychain refused the password; nothing was saved.": "钥匙串没能存下密码，这次什么都没保存。",
    "The Keychain refused the secret; nothing was saved.": "钥匙串没能存下这个密钥，这次什么都没保存。",

    // MARK: Check connection
    "The server address must start with https://.": "服务器地址要以 https:// 开头。",
    "Fill in the user name and save the password first.": "请先填好用户名，并保存密码。",
    "Connected, but the folder is not there yet. The first backup will make it.": "已连接，但这个文件夹还不存在。第一次备份时会自动创建。",
    "Connected. The folder holds a backup, so this Mac needs its recovery key.": "已连接。文件夹里已经有一份备份，这台 Mac 需要填入它的恢复密钥。",
    "Connected. The folder is ready.": "已连接，可以开始备份。",
    "Could not reach the folder: %@": "连不上这个文件夹：%@",
    "The endpoint must start with https://.": "服务地址要以 https:// 开头。",
    "Fill in the bucket and both keys first.": "请先填好存储桶和访问密钥 ID，并保存私有访问密钥。",
    "Connected. The bucket holds a backup, so this Mac needs its recovery key.": "已连接。存储桶里已经有一份备份，这台 Mac 需要填入它的恢复密钥。",
    "Connected. The bucket is empty and ready.": "已连接。存储桶是空的，可以开始备份。",
    "Could not reach the bucket: %@": "连不上存储桶：%@",

    // MARK: Recovery key and status
    "Recovery key": "恢复密钥",
    "The first backup into an empty bucket or folder makes the encryption key and keeps it in this Mac's Keychain. Copy its recovery key into your password manager: another Mac needs it to read or continue this backup, and without it nobody can open the backup.":
      "第一次备份到空的存储桶或文件夹时，会生成加密密钥，存在这台 Mac 的钥匙串里。请把恢复密钥复制到密码管理器：换一台 Mac 读取或接着备份都要用它，丢了它，谁也打不开这份备份。",
    "Copied. Paste it into your password manager.": "已复制，请粘贴到你的密码管理器里。",
    "Saved in the Keychain.": "已存到钥匙串。",
    "Backup status": "备份状态",
    "Up to date as of %@": "截至 %@，备份已是最新",
    "%ld uploads failed; they are retried later": "%ld 个文件没传上去，稍后会自动重试",
  ]
}
