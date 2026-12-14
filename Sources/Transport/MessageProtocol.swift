import Foundation

enum MessageKind: String, Codable {
    case info, done, waiting, error
}

enum MessageRequest: Codable {
    case show(id: String, kind: MessageKind, source: String, text: String)
    case dismiss(id: String)
    case connectDSH
    case codex(CodexEvent)
    case antigravity(AntigravityEvent)
    case review(HookReview)

    var rejection: MessageRejection? {
        switch self {
        case let .show(id, _, source, text):
            if let error = Self.validateID(id) { return error }
            if source.utf8.count > 256 { return .sourceTooLong }
            if text.utf8.count > 16_384 { return .textTooLong }
            if text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return .emptyText }
            return nil
        case let .dismiss(id):
            return Self.validateID(id)
        case let .codex(event):
            return event.valid ? nil : .malformed
        case let .antigravity(event):
            return event.valid ? nil : .malformed
        case let .review(review):
            return review.valid ? nil : .malformed
        case .connectDSH:
            return nil
        }
    }

    private static func validateID(_ id: String) -> MessageRejection? {
        if id.utf8.count > 256 { return .idTooLong }
        if id.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return .emptyID }
        return nil
    }
}

enum MessageReply: Codable {
    case accepted
    case rejected(MessageRejection)
    case allowOnce(UUID)
}

enum MessageRejection: String, Codable, LocalizedError {
    case malformed, emptyID, idTooLong, sourceTooLong, emptyText, textTooLong

    var errorDescription: String? {
        switch self {
        case .malformed: "Invalid message request."
        case .emptyID: "ID must not be blank."
        case .idTooLong: "ID exceeds 256 UTF-8 bytes."
        case .sourceTooLong: "Source exceeds 256 UTF-8 bytes."
        case .emptyText: "Text must not be blank."
        case .textTooLong: "Text exceeds 16384 UTF-8 bytes."
        }
    }
}
