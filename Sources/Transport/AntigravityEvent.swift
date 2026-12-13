import Foundation

// Only send metadata. The hook input also contains prompts and tool arguments.
struct AntigravityEvent: Codable {
    enum Kind: String, Codable {
        case running, question, answered, stopped, aborted
    }

    let id: UUID
    let workspace: String
    let kind: Kind
    let step: Int?

    var valid: Bool {
        guard !workspace.isEmpty, workspace.utf8.count <= 256,
              !workspace.contains("/"), !workspace.contains("\\"),
              workspace.rangeOfCharacter(from: .controlCharacters) == nil else { return false }
        if kind == .question || kind == .answered { return (step ?? -1) >= 0 }
        return step == nil
    }
}
