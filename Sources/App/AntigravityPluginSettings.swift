import AppKit
import Darwin

// A local plugin avoids editing the shared hooks.json or any enabled/trust settings.
struct AntigravityPlugin {
    private let config: URL
    private let files: [String: Data]
    private var plugins: URL { config.appendingPathComponent("plugins", isDirectory: true) }
    var directory: URL { plugins.appendingPathComponent("whale-pet", isDirectory: true) }

    init(home: URL, helper: URL) throws {
        config = home.standardizedFileURL.resolvingSymlinksInPath()
            .appendingPathComponent(".gemini/config", isDirectory: true)
        let path = helper.standardizedFileURL.path
        guard path.rangeOfCharacter(from: .controlCharacters) == nil,
              FileManager.default.isExecutableFile(atPath: path) else { throw PluginError.noHelper }
        let quoted = "'" + path.replacingOccurrences(of: "'", with: "'\\''") + "'"
        let handler: [String: Any] = ["type": "command", "command": "\(quoted) antigravity-hook", "timeout": 1]
        let question: [String: Any] = ["matcher": "^ask_question$", "hooks": [handler]]
        let hooks = ["PreInvocation": [handler], "Stop": [handler],
                     "PreToolUse": [question], "PostToolUse": [question]]
        let manifest = ["name": "whale-pet", "displayName": "鲸鱼娘 · 会话提醒", "version": "0.1.0",
                        "description": "在本机 Pet 显示桌面版的运行、提问和结束状态，不代替你审批或回答。"]
        let format: JSONSerialization.WritingOptions = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        files = ["plugin.json": try JSONSerialization.data(withJSONObject: manifest, options: format),
                 "hooks.json": try JSONSerialization.data(withJSONObject: ["whale-pet": hooks], options: format)]
    }

    // Reject links, foreign directories and shared writable configuration paths.
    private func exists(_ url: URL) throws -> Bool {
        var info = stat()
        guard lstat(url.path, &info) == 0 else {
            if errno == ENOENT { return false }
            throw PluginError.conflict
        }
        guard info.st_mode & S_IFMT == S_IFDIR, info.st_uid == geteuid(), info.st_mode & 0o022 == 0
        else { throw PluginError.conflict }
        return true
    }

    private func matches(_ url: URL, _ data: Data) throws -> Bool {
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard fd >= 0 else { return false }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? file.close() }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_uid == geteuid(),
              info.st_nlink == 1, info.st_size == data.count else { return false }
        return try file.read(upToCount: data.count + 1) == data
    }

    func installed() throws -> Bool {
        guard try exists(config.deletingLastPathComponent()), try exists(config) else { throw PluginError.noHome }
        guard try exists(plugins), try exists(directory) else { return false }
        let names = try FileManager.default.contentsOfDirectory(atPath: directory.path)
        guard Set(names) == Set(files.keys) else { throw PluginError.conflict }
        for (name, data) in files {
            guard try matches(directory.appendingPathComponent(name), data) else { throw PluginError.conflict }
        }
        return true
    }

    func install() throws {
        guard try !installed() else { return }
        if try !exists(plugins), mkdir(plugins.path, 0o700) != 0 { throw PluginError.conflict }
        // Publish both files together, never a partial plugin or a replacement.
        let stage = config.appendingPathComponent(".whale-pet-\(UUID().uuidString)", isDirectory: true)
        guard mkdir(stage.path, 0o700) == 0 else { throw PluginError.conflict }
        do {
            for (name, data) in files {
                let file = stage.appendingPathComponent(name)
                try data.write(to: file, options: .withoutOverwriting)
                guard chmod(file.path, 0o600) == 0 else { throw PluginError.conflict }
            }
            guard renamex_np(stage.path, directory.path, UInt32(RENAME_EXCL)) == 0 else { throw PluginError.conflict }
        } catch {
            if (try? exists(stage)) == true {
                for (name, data) in files {
                    let file = stage.appendingPathComponent(name)
                    if (try? matches(file, data)) == true { unlink(file.path) }
                }
                rmdir(stage.path)
            }
            throw error
        }
    }

    func remove() throws {
        guard try installed() else { throw PluginError.conflict }
        for name in ["hooks.json", "plugin.json"] {
            guard unlink(directory.appendingPathComponent(name).path) == 0 else { throw PluginError.conflict }
        }
        guard rmdir(directory.path) == 0 else { throw PluginError.conflict }
    }

    private enum PluginError: LocalizedError {
        case noHome, noHelper, conflict
        var errorDescription: String? {
            switch self {
            case .noHome: "请先打开并配置 Antigravity 桌面版，再重试。"
            case .noHelper: "未找到应用内的 petctl，请检查 Pet 是否完整。"
            case .conflict: "无法安全更改 Antigravity 的 whale-pet 插件。请核对目录权限、同名插件或手动修改的文件。"
            }
        }
    }
}

@MainActor
enum AntigravityPluginSettings {
    static func manage() -> Bool {
        do {
            let plugin = try AntigravityPlugin(home: FileManager.default.homeDirectoryForCurrentUser,
                                               helper: Bundle.main.bundleURL.appendingPathComponent("Contents/MacOS/petctl"))
            let removing = try plugin.installed()
            let alert = NSAlert()
            alert.messageText = removing ? "移除 Antigravity 会话提醒？" : "接收 Antigravity 会话提醒？"
            let detail = removing ? "只移除当前 Pet 安装的本地插件，并清空桌宠中的 Antigravity 会话。" :
                "安装本地插件，接收桌面版主会话的标识、工作区短名、提问步骤号和状态。不会代替你审批或回答。在 Antigravity 的 Customizations → Installed 中确认已启用。移动 Pet 前请先从这里移除。"
            alert.informativeText = detail + "\n\n" + plugin.directory.path
            alert.addButton(withTitle: removing ? "移除" : "安装")
            alert.addButton(withTitle: "取消")
            NSApp.activate()
            guard alert.runModal() == .alertFirstButtonReturn else { return false }
            if removing { try plugin.remove() } else { try plugin.install() }
            return removing
        } catch {
            let alert = NSAlert(error: error)
            NSApp.activate()
            alert.runModal()
            return false
        }
    }
}
