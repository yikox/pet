import Foundation

private struct AntigravityInput: Decodable {
    struct Tool: Decodable { let name: String }

    let hookEventName: String
    let conversationId: UUID
    let rootConversationId: UUID?
    let artifactDirectoryPath: String?
    let transcriptPath: String?
    let cwd: String?
    let workspacePaths: [String]?
    let toolCall: Tool?
    let stepIdx: Int?
    let fullyIdle: Bool?
    let terminationReason: String?

    var event: AntigravityEvent? {
        // App, IDE and CLI share plugins. Match the documented App path in the
        // payload only; never open either path or send it to the pet.
        let directory = "/.gemini/antigravity/brain/" + conversationId.uuidString.lowercased()
        guard rootConversationId == conversationId,
              artifactDirectoryPath?.lowercased().hasSuffix(directory) == true ||
              transcriptPath?.lowercased().hasSuffix(directory + "/.system_generated/logs/transcript.jsonl") == true
        else { return nil }

        let kind: AntigravityEvent.Kind
        switch hookEventName {
        case "PreInvocation": kind = .running
        case "PreToolUse" where toolCall?.name == "ask_question": kind = .question
        case "PostToolUse" where toolCall?.name == "ask_question": kind = .answered
        case "Stop":
            switch terminationReason {
            case "NO_TOOL_CALL", "TERMINAL_STEP_TYPE", "TERMINAL_CUSTOM_HOOK", "INJECTED_RESPONSE":
                guard fullyIdle == true else { return nil }
                kind = .stopped
            default: kind = .aborted // Cancellation, errors and exhausted limits are not completion notices.
            }
        default: return nil
        }
        let path = workspacePaths?.first ?? cwd ?? ""
        let name = (path as NSString).lastPathComponent
        let workspace = name.isEmpty || name == "/" || name.utf8.count > 256 ? "本地" : name
        return AntigravityEvent(id: conversationId, workspace: workspace, kind: kind,
                                step: kind == .question || kind == .answered ? stepIdx : nil)
    }
}

enum AntigravityHook {
    static func forward() {
        let input = readHook(AntigravityInput.self)
        if let event = input?.event {
            try? LocalMessageTransport.sendRequest(.antigravity(event), timeout: .milliseconds(150))
        }
        // Synchronous hooks must return JSON. For ask_question, allow delegates
        // to subsequent hooks and the default policy; it is NOT auto_approve.
        if input?.hookEventName == "PreToolUse", input?.toolCall?.name == "ask_question" {
            print(#"{"decision":"allow"}"#)
        } else {
            print("{}")
        }
    }
}
