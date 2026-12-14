import Darwin
import Foundation
import Security

// Do not turn an unfamiliar shape into a safe one by ignoring extra arguments.
// Non-object inputs for unrelated tools must not break their ordinary reminders.
struct HookArguments: Decodable {
    private enum Value: Decodable {
        case text(String), number(Int), flag(Bool), null, other
        init(from decoder: Decoder) throws {
            let value = try decoder.singleValueContainer()
            if value.decodeNil() { self = .null }
            else if let input = try? value.decode(String.self) { self = .text(input) }
            else if let input = try? value.decode(Int.self) { self = .number(input) }
            else if let input = try? value.decode(Bool.self) { self = .flag(input) }
            else { self = .other }
        }
    }

    private let fields: [String: Value]
    init(from decoder: Decoder) throws {
        fields = (try? [String: Value](from: decoder)) ?? [:]
    }

    func codex(in root: String) -> HookInspection? {
        guard fields.keys.allSatisfy({ ["command", "description"].contains($0) }),
              case let .text(command) = fields["command"],
              root == FileManager.default.currentDirectoryPath else { return nil }
        // Codex also reports managed-network approvals as Bash, with the
        // *original* command. These are never a grant to run that command.
        switch fields["description"] {
        case nil, .null: break
        case .text(let description) where !description.lowercased().contains("network-access"): break
        default: return nil
        }
        if command.hasPrefix("/bin/cat ") {
            let path = String(command.dropFirst(9))
            guard !path.hasPrefix("/"), !path.contains(" ") else { return nil }
            return HookInspection.read(path, in: root)
        }
        return HookInspection.query(command, in: root)
    }

    func antigravity(tool: String, roots: [String], cwd: String?) -> HookInspection? {
        switch tool {
        case "read_file":
            guard fields.keys.allSatisfy({ ["Path", "StartLine", "EndLine"].contains($0) }),
                  case let .text(path) = fields["Path"], path.hasPrefix("/"),
                  let root = roots.first(where: { path.hasPrefix($0 + "/") }) else { return nil }
            let relative = String(path.dropFirst(root.count + 1))
            if fields["StartLine"] == nil && fields["EndLine"] == nil {
                return HookInspection.read(relative, in: root)
            }
            guard case let .number(start) = fields["StartLine"], (1...10_000_000).contains(start),
                  case let .number(end) = fields["EndLine"], (start..<(start + 2000)).contains(end) else { return nil }
            return HookInspection.read(relative, in: root, offset: start, limit: end - start + 1)
        case "run_command":
            guard let cwd, roots.contains(cwd), case let .text(command) = fields["CommandLine"] else { return nil }
            for (key, value) in fields {
                switch (key, value) {
                case ("CommandLine", .text), ("toolSummary", .text), ("IsDaemon", .flag(false)),
                     ("BypassSandbox", .flag(false)), ("WaitMsBeforeAsync", .number),
                     ("NotificationTimeoutSeconds", .number): break
                default: return nil
                }
            }
            return HookInspection.query(command, in: cwd)
        default: return nil
        }
    }
}

// The original path and its identity stay in this short-lived process. Check
// again after the model round trip, not just when constructing its summary.
struct HookInspection: Equatable {
    let summary: HookReview.Summary
    private let device: dev_t
    private let inode: ino_t
    private let size: off_t
    private let changed: Int
    private let nanoseconds: Int

    private init?(_ summary: HookReview.Summary, path: String) {
        var info = stat(), volume = statfs()
        guard summary.valid, let resolved = realpath(path, nil) else { return nil }
        defer { free(resolved) }
        guard String(cString: resolved) == path, lstat(path, &info) == 0,
              statfs(path, &volume) == 0, volume.f_flags & UInt32(MNT_LOCAL) != 0 else { return nil }
        if summary.kind == "read" {
            guard info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1, info.st_size <= 512 * 1024 else { return nil }
        } else if info.st_mode & S_IFMT != S_IFDIR { return nil }
        self.summary = summary
        device = info.st_dev
        inode = info.st_ino
        size = info.st_size
        changed = info.st_ctimespec.tv_sec
        nanoseconds = info.st_ctimespec.tv_nsec
    }

    private static func project(_ root: String) -> Bool {
        guard root.hasPrefix("/"), root.utf8.count <= 1024, root != NSHomeDirectory(),
              root.rangeOfCharacter(from: .controlCharacters) == nil else { return false }
        let parts = root.lowercased().dropFirst().split(separator: "/", omittingEmptySubsequences: false)
        guard let first = parts.first, !["system", "applications", "private", "etc", "dev", "usr", "var", "bin", "sbin", "tmp"].contains(first),
              !(first == "users" && parts.count < 3) else { return false }
        return parts.allSatisfy { !$0.isEmpty && !$0.hasPrefix(".") && $0 != "library" }
    }

    fileprivate static func query(_ command: String, in root: String) -> Self? {
        // No shell parser, PATH search, interpolations, options or operands.
        guard command == "/bin/pwd" || command == "/bin/ls", project(root) else { return nil }
        return Self(.init(kind: command == "/bin/pwd" ? "pwd" : "list"), path: root)
    }

    fileprivate static func read(_ path: String, in root: String, offset: Int? = nil, limit: Int? = nil) -> Self? {
        let parts = path.split(separator: "/", omittingEmptySubsequences: false)
        guard project(root), !path.isEmpty, path.utf8.count <= 1024,
              parts.allSatisfy({ part in
                  guard let first = part.first, first != ".", first != "-", first != " " else { return false }
                  return part.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || "_ .-".contains($0)) }
              }),
              path.range(of: #"secret|passw|pwd|credential|cert|key|auth|cookie|token|private|wallet|login|identity|account|config|settings"#,
                         options: [.regularExpression, .caseInsensitive]) == nil else { return nil }
        let folder = parts.count > 1 ? parts[0].lowercased() : "project"
        let area = HookReview.Summary.areas.contains(folder) ? folder : "project"
        let summary = HookReview.Summary(kind: "read", area: area, ext: (path as NSString).pathExtension.lowercased(),
                                         offset: offset, limit: limit)
        return Self(summary, path: root + "/" + path)
    }

    static func decide(_ origin: HookReview.Origin, inspect: () -> Self?) -> Bool? {
        let host = getppid()
        let deadline = ContinuousClock.now.advanced(by: .seconds(10))
        guard trustedHost(host, for: origin), let before = inspect() else { return nil }
        let review = HookReview(request: UUID(), origin: origin, summary: before.summary)
        guard let allow = try? LocalMessageTransport.review(review) else { return nil }
        guard allow else { return false }
        guard before == inspect(), host == getppid(), .now < deadline else { return nil }
        return true
    }

    private static func trustedHost(_ pid: pid_t, for origin: HookReview.Origin) -> Bool {
        guard pid > 1 else { return false }
        let constraint: String
        switch origin {
        case .codex(let event):
            guard event.owner == pid else { return false }
            constraint = #"certificate leaf[subject.OU] = "2DC432GLL2" and identifier "codex""#
        case .antigravity:
            constraint = #"certificate leaf[subject.OU] = "EQHXZ8M8AV" and (identifier "language_server" or identifier "com.google.antigravity" or identifier "agy-desktop-helper")"#
        }
        let attributes = [kSecGuestAttributePid as String: NSNumber(value: pid)] as CFDictionary
        var code: SecCode?, rule: SecRequirement?
        guard SecCodeCopyGuestWithAttributes(nil, attributes, [], &code) == errSecSuccess, let code,
              SecRequirementCreateWithString(("anchor apple generic and " + constraint) as CFString, [], &rule) == errSecSuccess,
              let rule else { return false }
        return SecCodeCheckValidity(code, [], rule) == errSecSuccess
    }
}
