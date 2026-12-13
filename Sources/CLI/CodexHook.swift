import Darwin
import Foundation

// Decode only metadata. In particular, don't use prompt/response text as a
// title, inspect tool arguments, or follow Codex's transcript_path.
private struct HookInput: Decodable {
    let hook_event_name: String
    let session_id: String
    let turn_id: String?
    let cwd: String
    let agent_id: String?
    let kind: String?
    let status: String?
    let tool_name: String?
    let review_only: Bool?

    var event: CodexEvent? {
        guard agent_id == nil, review_only != true else { return nil }
        let action: CodexEvent.Kind
        switch hook_event_name {
        case "PreModelRequest" where kind == "sampling": action = .running
        case "PostModelRequest" where kind == "sampling" && (status == "failed" || status == "cancelled"):
            action = .failed // An attempt can be retried in the same turn.
        case "PermissionRequest": action = .approval
        case "PreToolUse" where tool_name == "request_user_input": action = .question
        case "Stop": action = .stopped
        case "Interrupt": action = .interrupted
        case "SessionEnd": action = .closed
        default: return nil
        }
        let name = (cwd as NSString).lastPathComponent
        let short = name.isEmpty || name == "/" || name.utf8.count > 256 ? "本地" : name
        let pid = getppid()
        let event = CodexEvent(id: session_id, turn: turn_id, workspace: short, kind: action,
                               owner: CodexEvent.isCodexProcess(pid) ? pid : nil)
        return event.valid ? event : nil
    }
}

enum CodexHook {
    static func forward() {
        // Drain oversized stdin without retaining it. Return no stdout, stderr,
        // prompt changes, or approval decision, even if the pet isn't running.
        let limit = 4 * 1024 * 1024
        var data = Data()
        var oversized = false
        do {
            while let part = try FileHandle.standardInput.read(upToCount: 64 * 1024), !part.isEmpty {
                if data.count + part.count > limit { oversized = true }
                if !oversized { data.append(part) }
            }
            guard !oversized, let event = try JSONDecoder().decode(HookInput.self, from: data).event else { return }
            try LocalMessageTransport.sendRequest(.codex(event), timeout: .milliseconds(150))
        } catch { return }
    }
}
