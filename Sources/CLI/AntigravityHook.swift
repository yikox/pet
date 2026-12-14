import Foundation

private struct AntigravityInput: Decodable {
    struct Tool: Decodable {
        let name: String
        let id: String?
        let args: HookArguments?
    }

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

    var desktopRoot: Bool {
        // App, IDE and CLI share plugins. Match the documented App path in the
        // payload only; never open either path or send it to the pet.
        let directory = "/.gemini/antigravity/brain/" + conversationId.uuidString.lowercased()
        return rootConversationId == conversationId &&
            (artifactDirectoryPath?.lowercased().hasSuffix(directory) == true ||
             transcriptPath?.lowercased().hasSuffix(directory + "/.system_generated/logs/transcript.jsonl") == true)
    }

    var event: AntigravityEvent? {
        guard desktopRoot else { return nil }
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
    static func forward(review: Bool) {
        let input = readHook(AntigravityInput.self)
        if review {
            guard let input, input.desktopRoot, input.hookEventName == "PreToolUse",
                  let call = input.toolCall, let id = call.id, let args = call.args,
                  let step = input.stepIdx, let roots = input.workspacePaths, !roots.isEmpty,
                  call.name == "read_file" || call.name == "run_command" else { print("{}"); return }
            let origin = HookReview.Origin.antigravity(id: input.conversationId, call: id, step: step)
            let grant = HookInspection.decide(origin) {
                args.antigravity(tool: call.name, roots: roots, cwd: input.cwd)
            }
            print(grant == true ? #"{"decision":"auto_approve"}"# : "{}")
            return
        }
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
