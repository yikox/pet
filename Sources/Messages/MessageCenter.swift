import Foundation

struct PetMessage: Equatable {
    let id: String
    let kind: MessageKind
    let source: String
    let text: String
    let createdAt: Date
    let session: AgentSession?
}

@MainActor
final class MessageCenter {
    private struct Entry {
        var message: PetMessage
        var remaining: Duration?
    }

    // The array retains first-arrival order even when an upsert changes priority.
    private var entries: [Entry] = []
    private var visibleID: String?
    // The display cannot be visible while the system is asleep.
    private let clock = SuspendingClock()
    private var deadline: SuspendingClock.Instant?
    private var timer: Task<Void, Never>?

    var messages: [PetMessage] {
        let current = entries.map(\.message)
        return current.filter { $0.session?.phase == .approval }
            + current.filter { $0.session?.phase != .approval && $0.kind.visibleLifetime == nil }
            + current.filter { $0.kind.visibleLifetime != nil }
    }

    var onChange: (() -> Void)?

    init() {}

    deinit { timer?.cancel() }

    func upsert(id: String, kind: MessageKind, source: String, text: String, session: AgentSession? = nil) {
        let index = entries.firstIndex { $0.message.id == id }
        let old = index.map { entries[$0].message }
        let message = PetMessage(
            id: id, kind: kind, source: source, text: text, createdAt: old?.createdAt ?? Date(), session: session
        )
        // A title arriving late must not restart the visible lifetime of a completion.
        if let session, let index, old?.session?.key == session.key,
           old?.session?.event == session.event, old?.kind == kind {
            entries[index].message = message
            if old != message { onChange?() }
            return
        }
        let entry = Entry(message: message, remaining: kind.visibleLifetime)
        if let index {
            entries[index] = entry
        } else {
            entries.append(entry)
        }

        if visibleID == id {
            cancelTimer()
            startTimer(for: id, remaining: entry.remaining)
        }
        if old != message { onChange?() }
    }

    func dismiss(id: String) {
        guard let index = entries.firstIndex(where: { $0.message.id == id }) else { return }
        if visibleID == id {
            cancelTimer()
            visibleID = nil
        }
        entries.remove(at: index)
        onChange?()
    }

    func setVisibleID(_ id: String?) {
        let next = id.flatMap { id in entries.firstIndex { $0.message.id == id } }
        let nextID = next.map { entries[$0].message.id }
        guard visibleID != nextID else { return }

        if let deadline, let index = entries.firstIndex(where: { $0.message.id == visibleID }) {
            entries[index].remaining = max(.zero, clock.now.duration(to: deadline))
        }
        cancelTimer()
        visibleID = nextID
        if let next, let nextID {
            startTimer(for: nextID, remaining: entries[next].remaining)
        }
    }

    private func startTimer(for id: String, remaining: Duration?) {
        guard let remaining else { return }
        let deadline = clock.now.advanced(by: remaining)
        self.deadline = deadline
        timer = Task { [weak self, clock] in
            do {
                try await clock.sleep(until: deadline, tolerance: .zero)
            } catch {
                return
            }
            // On the main actor, a cancelled task cannot dismiss the replacement.
            guard !Task.isCancelled, self?.visibleID == id else { return }
            self?.dismiss(id: id)
        }
    }

    private func cancelTimer() {
        timer?.cancel()
        timer = nil
        deadline = nil
    }
}

private extension MessageKind {
    var visibleLifetime: Duration? {
        switch self {
        case .info: .seconds(5)
        case .done: .seconds(10)
        case .waiting, .error: nil
        }
    }
}
