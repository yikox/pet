import AppKit
import Darwin

// Own a standalone file only. Never rewrite another hook, config.toml, or
// Codex's trust database. An existing/edited file requires manual review.
struct CodexHookFile {
    enum Installation { case absent, legacy, current }

    let url: URL
    private let contents: Data
    private let legacyContents: Data

    init(home: URL, helper: URL) throws {
        let directory = home.standardizedFileURL
        try Self.checkHome(directory)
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
        legacyContents = try Self.encode(hooks)
        let review: [String: Any] = ["type": "command", "command": "exec \(quoted) codex-review", "timeout": 12]
        hooks["PermissionRequest"] = [["hooks": [review]]]
        contents = try Self.encode(hooks)
    }

    private static func encode(_ hooks: [String: [[String: Any]]]) throws -> Data {
        try JSONSerialization.data(withJSONObject: ["description": "Pet · Codex 会话提醒", "hooks": hooks],
                                   options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
    }

    private static func checkHome(_ directory: URL) throws {
        var info = stat()
        guard directory.path != "/", lstat(directory.path, &info) == 0 else { throw SettingError.noHome }
        guard info.st_mode & S_IFMT == S_IFDIR, info.st_uid == geteuid(), info.st_mode & 0o022 == 0,
              directory.resolvingSymlinksInPath().path == directory.path else { throw SettingError.conflict }
    }

    func installation() throws -> Installation {
        try Self.checkHome(url.deletingLastPathComponent())
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard fd >= 0 else {
            if errno == ENOENT { return .absent }
            throw SettingError.conflict
        }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? file.close() }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_uid == geteuid(),
              info.st_mode & 0o022 == 0, info.st_nlink == 1,
              info.st_size == contents.count || info.st_size == legacyContents.count else { throw SettingError.conflict }
        let data = try file.read(upToCount: max(contents.count, legacyContents.count) + 1)
        if data == contents { return .current }
        if data == legacyContents { return .legacy }
        throw SettingError.conflict
    }

    func install() throws {
        guard try installation() == .absent else { throw SettingError.conflict }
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

    func remove(_ expected: Installation) throws {
        guard expected != .absent, try installation() == expected, unlink(url.path) == 0 else {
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
            let installation = try file.installation()
            let alert = NSAlert()
            let detail: String
            let action: String
            switch installation {
            case .absent:
                alert.messageText = "安装 Codex 会话提醒？"
                detail = """
                为本机共用此配置的 Codex 客户端安装 Hooks。会话提醒向桌宠发送会话和轮次标识、工作区短名、状态与进程号。
                Pet 的「AI 辅助审批」默认关闭。另行开启后，符合条件的工具请求只以脱敏的只读操作摘要发送给你配置的模型，可能影响 Codex 的原生自动审批。
                请自行在 Codex 设置 → Hooks 中核对并信任。移动 Pet 前请先从这里移除。
                """
                action = "安装"
            case .legacy:
                alert.messageText = "移除旧版 Codex 会话提醒？"
                detail = "只移除旧版 Hooks，清空桌宠中的 Codex 会话并关闭这一端的辅助审批。若要使用新版，请移除后再次点击同一菜单安装，并自行在 Codex 设置 → Hooks 中核对并信任。"
                action = "移除旧版"
            case .current:
                alert.messageText = "移除 Codex 会话提醒？"
                detail = "只移除当前 Pet 创建的 Hooks，清空桌宠中的 Codex 会话并关闭这一端的辅助审批。保留补充规则和共用模型设置。"
                action = "移除"
            }
            alert.informativeText = detail + "\n\n" + file.url.path
            alert.addButton(withTitle: action)
            alert.addButton(withTitle: "取消")
            NSApp.activate()
            guard alert.runModal() == .alertFirstButtonReturn else { return false }
            if installation == .absent {
                try file.install()
                return false
            }
            try file.remove(installation)
            return true
        } catch {
            let alert = NSAlert(error: error)
            NSApp.activate()
            alert.runModal()
            return false
        }
    }
}
