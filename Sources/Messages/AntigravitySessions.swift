import Foundation

// Antigravity runs hooks synchronously, without a persistent turn ID. A new
// invocation can reuse a conversation after Stop. Never infer state from text.
@MainActor
final class AntigravitySessions {
    private struct Entry {
        let row: AgentSession
        let step: Int?
        var expires: ContinuousClock.Instant
        var opened = false
    }

    private let onChange: ([AgentSession]) -> Void
    private var entries: [Entry] = []
    private var expiry: Task<Void, Never>?

    init(onChange: @escaping ([AgentSession]) -> Void) { self.onChange = onChange }
    deinit { expiry?.cancel() }

    func receive(_ event: AntigravityEvent) {
        guard event.valid else { return }
        let id = event.id.uuidString.lowercased()
        let index = entries.firstIndex { $0.row.id == id }
        let old = index.map { entries[$0] }
        let phase: SessionPhase
        switch event.kind {
        case .running: phase = .running
        case .question: phase = .question
        case .answered:
            guard old?.row.phase == .question, old?.step == event.step else { return }
            phase = .running
        case .stopped: phase = .ended
        case .aborted:
            guard let index, old?.row.phase != .ended else { return }
            entries.remove(at: index)
            publish()
            return
        }

        let step = phase == .question ? event.step : nil
        let deadline = ContinuousClock.now.advanced(by: .seconds(phase == .ended ? 1800 : 3600))
        if let index, old?.row.phase == phase, old?.step == step {
            entries[index].expires = deadline
            return
        }
        let row = AgentSession(source: .antigravity, id: id, workspace: event.workspace,
                               title: "本地会话 · \(id.suffix(8))", phase: phase, event: UUID())
        if let index { entries.remove(at: index) }
        entries.insert(Entry(row: row, step: step, expires: deadline), at: 0)
        if entries.count > 128 {
            entries.remove(at: entries.lastIndex { $0.row.phase == .ended } ?? entries.count - 1)
        }
        publish()
    }

    func opened(id: String, event: UUID) {
        guard let index = entries.firstIndex(where: {
            $0.row.id == id && $0.row.event == event && $0.row.phase == .ended
        }) else { return }
        // Keep this Stop deduplicated until the next invocation or expiry.
        entries[index].opened = true
        publish()
    }

    func clear() {
        entries.removeAll()
        publish()
    }

    private func publish() {
        expiry?.cancel()
        if let next = entries.map(\.expires).min() {
            expiry = Task { [weak self] in
                do { try await Task.sleep(until: next, clock: .continuous) } catch { return }
                guard let self, !Task.isCancelled else { return }
                self.entries.removeAll { $0.expires <= .now }
                self.publish()
            }
        }
        onChange(entries.filter { !$0.opened }.map(\.row))
    }
}
