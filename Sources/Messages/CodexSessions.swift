import Darwin
import Foundation

// Codex sends edges, not the full snapshots used by DSH. Keep only the last
// observed turn per thread. Nothing here reads or persists chat history.
@MainActor
final class CodexSessions {
    private struct Turn: Equatable {
        let id: String
        let turn: String
    }

    private struct Entry {
        let key: Turn
        let row: AgentSession
        let owner: pid_t?
        var expires: ContinuousClock.Instant
    }

    private let onChange: ([AgentSession]) -> Void
    private var entries: [Entry] = []
    private var retired: [Turn] = []
    private var watchers: [pid_t: DispatchSourceProcess] = [:]
    private var expiry: Task<Void, Never>?

    init(onChange: @escaping ([AgentSession]) -> Void) { self.onChange = onChange }

    deinit {
        expiry?.cancel()
        watchers.values.forEach { $0.cancel() }
    }

    func running(_ event: CodexEvent) -> Bool {
        entries.contains { $0.key.id == event.id && $0.key.turn == event.turn &&
            $0.row.phase == .running && $0.row.workspace == event.workspace &&
            $0.owner == event.owner && $0.owner != nil }
    }

    func receive(_ event: CodexEvent, note: String? = nil) {
        guard event.valid else { return }
        let index = entries.firstIndex { $0.key.id == event.id }
        let old = index.map { entries[$0] }
        if event.kind == .closed {
            guard let old, old.owner == event.owner || old.owner == nil || event.owner == nil else { return }
            retire(old.key)
            entries.removeAll { $0.key == old.key }
            publish()
            return
        }
        guard let turn = event.turn else { return }
        let key = Turn(id: event.id, turn: turn)
        guard !retired.contains(key) else { return }
        if let old, old.key != key {
            // A delayed result must not replace a newer turn on the same thread.
            guard event.kind == .running else { return }
            retire(old.key)
        }
        let phase: SessionPhase
        switch event.kind {
        case .running: phase = .running
        case .approval: phase = .approval
        case .question: phase = .question
        case .stopped: phase = .ended
        case .failed, .interrupted:
            // A model request can retry in the same turn. A user interrupt is
            // terminal, even if it raced ahead of an asynchronous start hook.
            if event.kind == .interrupted { retire(key) }
            guard let index, old?.row.phase != .ended else { return }
            entries.remove(at: index)
            publish()
            return
        case .closed: return
        }

        // A one-shot deadline bounds stale badges when Codex can't send its
        // final event. Normal process exits are handled immediately, below.
        let deadline = ContinuousClock.now.advanced(by: .seconds(phase == .ended ? 1800 : 3600))
        if let index, let old, old.key == key {
            if old.row.phase == .ended { return }
            if old.row.phase == phase && old.owner == event.owner && old.row.approvalNote == note {
                entries[index].expires = deadline
                return
            }
        }
        // A permission request can carry the command's working directory.
        // Prefer the workspace from the start of this turn when available.
        let workspace = old.flatMap { $0.key == key ? $0.row.workspace : nil } ?? event.workspace
        let row = AgentSession(source: .codex, id: event.id, workspace: workspace,
                               title: "本地会话 · \(event.id.suffix(8))", phase: phase, event: UUID(), approvalNote: note)
        let entry = Entry(key: key, row: row, owner: event.owner, expires: deadline)
        if let index { entries.remove(at: index) }
        entries.insert(entry, at: 0)
        if entries.count > 128 {
            let drop = entries.lastIndex { $0.row.phase == .ended } ?? entries.count - 1
            retire(entries.remove(at: drop).key)
        }
        publish()
    }

    func opened(id: String, event: UUID) {
        guard let index = entries.firstIndex(where: {
            $0.key.id == id && $0.row.event == event && $0.row.phase == .ended
        }) else { return }
        retire(entries.remove(at: index).key)
        publish()
    }

    func clear() {
        entries.removeAll()
        retired.removeAll()
        publish()
    }

    private func retire(_ key: Turn) {
        retired.append(key)
        if retired.count > 256 { retired.removeFirst() }
    }

    private func publish() {
        let owners = Set(entries.compactMap(\.owner))
        for pid in watchers.keys where !owners.contains(pid) {
            watchers.removeValue(forKey: pid)?.cancel()
        }
        for pid in owners where watchers[pid] == nil && CodexEvent.isCodexProcess(pid) {
            let source = DispatchSource.makeProcessSource(identifier: pid, eventMask: .exit, queue: .main)
            source.setEventHandler { [weak self] in
                guard let self else { return }
                self.entries.removeAll { $0.owner == pid }
                self.publish()
            }
            watchers[pid] = source
            source.resume()
        }
        expiry?.cancel()
        if let next = entries.map(\.expires).min() {
            expiry = Task { [weak self] in
                do { try await Task.sleep(until: next, clock: .continuous) } catch { return }
                guard let self, !Task.isCancelled else { return }
                self.entries.removeAll { $0.expires <= .now }
                self.publish()
            }
        }
        onChange(entries.map(\.row))
    }
}
