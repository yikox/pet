import Darwin
import Foundation

// This is the entire Codex wire payload. Hook input may contain private text;
// it must never be serialized, forwarded wholesale, or written to a log.
struct CodexEvent: Codable {
    enum Kind: String, Codable {
        case running, approval, question, stopped, failed, interrupted, closed
    }

    let id: String
    let turn: String?
    let workspace: String
    let kind: Kind
    let owner: pid_t?

    static func isValidSessionID(_ id: String) -> Bool {
        // A single opaque path segment, never the special /threads/new route.
        guard !id.isEmpty, id.utf8.count <= 128, id.lowercased() != "new" else { return false }
        return id.utf8.allSatisfy { byte in
            switch byte {
            case 48...57, 65...90, 97...122, 45, 95: true
            default: false
            }
        }
    }

    var valid: Bool {
        guard Self.isValidSessionID(id), !workspace.isEmpty, workspace.utf8.count <= 256,
              !workspace.contains("/"), !workspace.contains("\\"),
              workspace.rangeOfCharacter(from: .controlCharacters) == nil,
              owner.map({ $0 > 1 }) ?? true else { return false }
        if kind == .closed { return turn == nil }
        guard let turn else { return false }
        return !turn.isEmpty && turn.utf8.count <= 256 && turn.rangeOfCharacter(from: .controlCharacters) == nil
    }

    // Recognize only the Codex process that launched the helper. Never monitor
    // an unrelated shell/editor or enumerate other sessions on the machine.
    static func isCodexProcess(_ pid: pid_t) -> Bool {
        var name = [CChar](repeating: 0, count: 64)
        guard pid > 1, proc_name(pid, &name, UInt32(name.count)) > 0 else { return false }
        return String(cString: name) == "codex"
    }
}
