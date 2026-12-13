import AppKit
import Darwin

// Own a standalone file only. Never rewrite another hook, config.toml, or
// Codex's trust database. An existing/edited file requires manual review.
struct CodexHookFile {
    let url: URL
    private let contents: Data

    init(home: URL, helper: URL) throws {
        let directory = home.standardizedFileURL.resolvingSymlinksInPath()
        var info = stat()
        guard directory.path != "/", lstat(directory.path, &info) == 0,
              info.st_mode & S_IFMT == S_IFDIR, info.st_uid == geteuid() else {
            throw SettingError.noHome
        }
        url = directory.appendingPathComponent("hooks.json")
        let path = helper.standardizedFileURL.path
        guard path.rangeOfCharacter(from: .controlCharacters) == nil,
              FileManager.default.isExecutableFile(atPath: path) else { throw SettingError.noHelper }
        let quoted = "'" + path.replacingOccurrences(of: "'", with: "'\\''") + "'"
        let command = "exec \(quoted) codex-hook"
        var hooks = [String: [[String: Any]]]()
        for name in ["PreModelRequest", "PostModelRequest", "PermissionRequest", "PreToolUse",
                     "Stop", "Interrupt", "SessionEnd"] {
            var handler: [String: Any] = ["type": "command", "command": command, "timeout": 1]
            // Background hooks can't block, rewrite, or decide approvals.
            // Codex always runs SessionEnd synchronously.
            if name != "SessionEnd" { handler["async"] = true }
            var group: [String: Any] = ["hooks": [handler]]
            if name == "PreToolUse" { group["matcher"] = "^request_user_input$" }
            hooks[name] = [group]
        }
        contents = try JSONSerialization.data(withJSONObject: ["description": "Pet · Codex 会话提醒", "hooks": hooks],
                                              options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
    }

    func installed() throws -> Bool {
        var info = stat()
        guard lstat(url.path, &info) == 0 else {
            if errno == ENOENT { return false }
            throw SettingError.conflict
        }
        guard info.st_mode & S_IFMT == S_IFREG, info.st_uid == geteuid(), info.st_nlink == 1,
              info.st_size == contents.count, url.resolvingSymlinksInPath() == url,
              try Data(contentsOf: url) == contents else { throw SettingError.conflict }
        return true
    }

    func install() throws {
        guard try !installed() else { return }
        let fd = open(url.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw SettingError.conflict }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        do {
            try file.write(contentsOf: contents)
            try file.close()
        } catch {
            // A failed write must not leave a broken Codex config behind or
            // remove a file another writer substituted in the meantime.
            var created = stat(), current = stat()
            if fstat(fd, &created) == 0, lstat(url.path, &current) == 0,
               current.st_dev == created.st_dev, current.st_ino == created.st_ino,
               url.resolvingSymlinksInPath() == url { unlink(url.path) }
            throw error
        }
    }

    func remove() throws {
        guard try installed(), url.lastPathComponent == "hooks.json", unlink(url.path) == 0 else {
            throw SettingError.conflict
        }
    }

    private enum SettingError: LocalizedError {
        case noHome, noHelper, conflict
        var errorDescription: String? {
            switch self {
            case .noHome: "请先在这台 Mac 上打开并配置 Codex，再重试。"
            case .noHelper: "未找到应用内的 petctl，请检查 Pet 是否完整。"
            case .conflict: "无法安全更改 Codex 的 hooks.json。已有配置或手动修改的文件不会被覆盖，请先核对。"
            }
        }
    }
}

@MainActor
enum CodexHookSettings {
    // Called only from the status menu. Return true when the user removed Pet.
    static func manage() -> Bool {
        do {
            let home: URL
            if let path = ProcessInfo.processInfo.environment["CODEX_HOME"], path.hasPrefix("/") {
                home = URL(fileURLWithPath: path, isDirectory: true)
            } else {
                home = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".codex")
            }
            let file = try CodexHookFile(home: home, helper: Bundle.main.bundleURL.appendingPathComponent("Contents/MacOS/petctl"))
            let removing = try file.installed()
            let alert = NSAlert()
            alert.messageText = removing ? "移除 Codex 会话提醒？" : "接收 Codex 会话提醒？"
            let detail = removing ? "只移除当前 Pet 创建的 Hooks，并清空桌宠中的 Codex 会话。" :
                "为本机共用此配置的 Codex 客户端安装 Hooks。只向桌宠发送会话和轮次标识、工作区短名、状态与进程号，不代替你审批。请在 Codex 设置 → Hooks 中核对并信任。移动 Pet 前请先从这里移除。"
            alert.informativeText = detail + "\n\n" + file.url.path
            alert.addButton(withTitle: removing ? "移除" : "安装")
            alert.addButton(withTitle: "取消")
            NSApp.activate()
            guard alert.runModal() == .alertFirstButtonReturn else { return false }
            if removing { try file.remove() } else { try file.install() }
            return removing
        } catch {
            let alert = NSAlert(error: error)
            NSApp.activate()
            alert.runModal()
            return false
        }
    }
}
