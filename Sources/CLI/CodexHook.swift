import Darwin
import Foundation

// Never use prompt/response text as a title or follow transcript_path.
private struct HookInput: Decodable {
    let hook_event_name: String
    let session_id: String
    let turn_id: String?
    let cwd: String
    let agent_id: String?
    let agent_type: String?
    let kind: String?
    let status: String?
    let tool_name: String?
    let review_only: Bool?
    let permission_mode: String?
    let tool_input: HookArguments?

    var event: CodexEvent? {
        guard agent_id == nil, agent_type == nil, review_only != true else { return nil }
        // ModelRequestHookInput doesn't require a kind. If supplied, ignore
        // non-sampling work rather than making it eligible for a tool review.
        let sampling = kind == nil || kind == "sampling"
        let action: CodexEvent.Kind
        switch hook_event_name {
        case "PreModelRequest" where sampling: action = .running
        case "PostModelRequest" where sampling && (status == "failed" || status == "cancelled"):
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
    static func forward(review: Bool) {
        guard let input = readHook(HookInput.self), let event = input.event else { return }
        // The old asynchronous codex-hook command is always reminder-only.
        // Empty stdout on a synchronous request defers to the native reviewer.
        if review, event.kind == .approval, input.permission_mode == "default", input.tool_name == "Bash",
           let arguments = input.tool_input,
           let allow = HookInspection.decide(.codex(event), inspect: { arguments.codex(in: input.cwd) }) {
            if allow {
                print(#"{"hookSpecificOutput":{"hookEventName":"PermissionRequest","decision":{"behavior":"allow"}}}"#)
            }
            return // Pet already handled the reminder when it didn't grant.
        }
        try? LocalMessageTransport.sendRequest(.codex(event), timeout: .milliseconds(150))
    }
}
