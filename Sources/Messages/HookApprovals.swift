import Foundation

// A synchronous hook owns exactly one reply socket, not an approval queue.
// Its caller is still waiting for the native permissions flow to continue.
@MainActor
final class HookApprovals {
    private enum Invocation: Equatable {
        case codex(UUID) // PermissionRequest has no persistent tool-call ID.
        case antigravity(UUID, String)
    }

    private final class Check {
        let review: HookReview
        let row: AgentSession
        let reply: (Bool) -> Bool
        let deadline = ContinuousClock.now.advanced(by: .seconds(9))
        var work: Task<Void, Never>?
        var timer: Task<Void, Never>?

        init(_ review: HookReview, _ row: AgentSession, _ reply: @escaping (Bool) -> Bool) {
            self.review = review
            self.row = row
            self.reply = reply
        }
    }

    private unowned let sessions: SessionCenter
    private var settings: ApprovalSettings { sessions.approvalSettings }
    private var checks: [SessionKey: Check] = [:]
    private var recent: [Invocation] = []

    init(sessions: SessionCenter) { self.sessions = sessions }

    func start(_ review: HookReview, reply: @escaping (Bool) -> Bool) {
        let key: SessionKey, invocation: Invocation
        switch review.origin {
        case .codex(let event):
            key = SessionKey(source: .codex, id: event.id)
            invocation = .codex(review.request)
        case let .antigravity(id, call, _):
            key = SessionKey(source: .antigravity, id: id.uuidString.lowercased())
            invocation = .antigravity(id, call)
        }
        let mode = settings.mode(for: key.source)
        guard review.valid, !recent.contains(invocation) else { _ = reply(false); return }
        recent.append(invocation)
        if recent.count > 256 { recent.removeFirst() }
        guard mode != .off, checks[key] == nil, checks.count < 4,
              let row = sessions.sessions.first(where: { $0.key == key && $0.phase == .running }),
              let data = try? JSONEncoder().encode(review.summary) else {
            if reply(false), case .codex(let event) = review.origin { sessions.codex.receive(event) }
            return
        }
        if case .codex(let event) = review.origin, !sessions.codex.running(event) {
            if reply(false) { sessions.codex.receive(event) }
            return
        }

        let check = Check(review, row, reply)
        checks[key] = check
        check.timer = Task { [weak self, weak check] in
            guard let check else { return }
            do { try await Task.sleep(until: check.deadline, clock: .continuous) } catch { return }
            self?.finish(check, note: "AI 核验超时，交回原生审批。")
        }
        check.work = Task { [weak self, weak check] in
            guard let self, let check, !Task.isCancelled else { return }
            do {
                let result = try await settings.review(summary: String(decoding: data, as: UTF8.self), for: key.source)
                guard !Task.isCancelled, settings.mode(for: key.source) == mode else { return }
                let grant = result.allow && mode == .auto && ContinuousClock.now < check.deadline
                let note = grant ? "已向本机 Hook 发送单次批准" :
                    (result.allow && mode == .suggest ? "AI 建议通过，交回原生审批" : "交回原生审批")
                finish(check, grant: grant, note: "\(note) · \(result.reason)")
            } catch {
                guard !Task.isCancelled else { return }
                let reason = (error as? ApprovalModelError)?.errorDescription ?? "AI 核验失败。"
                finish(check, note: "交回原生审批 · \(reason)")
            }
        }
    }

    private func finish(_ check: Check, grant: Bool = false, note: String? = nil) {
        let key = check.row.key
        guard checks[key] === check else { return }
        checks.removeValue(forKey: key)
        check.timer?.cancel()
        check.work?.cancel()
        guard check.reply(grant), let note else { return }
        settings.record("\(key.source.displayName) · \(check.review.summary.kind) · \(note)")
        // PreToolUse does not imply an Antigravity permission prompt. Never
        // invent a waiting bubble for a tool that may need no approval at all.
        if !grant, case .codex(let event) = check.review.origin { sessions.codex.receive(event, note: note) }
    }

    func settingsChanged(_ sources: Set<SessionSource>) {
        for check in checks.values where sources.contains(check.row.source) {
            finish(check, note: "设置已变更，交回原生审批。")
        }
    }

    func prune() {
        for check in checks.values where !sessions.sessions.contains(check.row) { finish(check) }
    }

    func disconnect(_ request: UUID? = nil) {
        for check in checks.values where request == nil || request == check.review.request { finish(check) }
    }
}
