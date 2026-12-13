import Foundation

enum SessionPhase: String, Codable, CaseIterable {
    case approval, question, running, ended
}

struct DSHSession: Equatable, Codable {
    let id: String
    let workspace: String
    let title: String
    let phase: SessionPhase
    // Changes for a new question, even when the phase and title are unchanged.
    let event: UUID

    var messageID: String { "pet.dsh.\(event.uuidString)" }
}

struct SessionOpen: Codable {
    let id: String
    let request: UUID
}

struct SessionSnapshot: Decodable {
    struct Receipt: Decodable {
        let request: UUID
        let opened: Bool
    }
    let sessions: [DSHSession]
    let receipt: Receipt?

    var valid: Bool {
        sessions.count <= 256 && Set(sessions.map(\.id)).count == sessions.count
            && Set(sessions.map(\.event)).count == sessions.count
            && sessions.allSatisfy { row in
                !row.id.isEmpty && row.id.utf8.count <= 256 && row.title.utf8.count <= 512
                    && row.workspace.utf8.count <= 256 && !row.title.isEmpty
            }
    }
}

@MainActor
final class SessionCenter {
    private let center: MessageCenter
    private var muted: Set<UUID> = []
    private var pending: (request: UUID, messageID: String)?
    private var timeout: Task<Void, Never>?
    private(set) var sessions: [DSHSession] = []
    private(set) var connected = false
    private(set) var openingID: String?
    var onChange: (() -> Void)?
    var onOpened: (() -> Void)?
    var onOpenFailed: (() -> Void)?
    var send: ((SessionOpen) -> Void)?

    init(center: MessageCenter) { self.center = center }

    func receive(_ snapshot: SessionSnapshot) {
        if let receipt = snapshot.receipt, pending?.request == receipt.request {
            finish(opened: receipt.opened)
        }
        let next = SessionPhase.allCases.flatMap { phase in snapshot.sessions.filter { $0.phase == phase } }
        guard next != sessions || !connected else { return }
        let previous = sessions
        connected = true
        sessions = next
        let live = Set(next.map(\.event))
        muted.formIntersection(live)
        for old in previous where old.phase != .running && !live.contains(old.event) {
            center.dismiss(id: old.messageID)
        }
        // An acknowledged or expired bubble is not the session itself. Keep the row
        // until DSH clears it, without reviving the bubble on an unrelated change.
        let showing = Set(center.messages.map(\.id))
        let existing = Set(previous.map(\.event))
        for row in next where row.phase != .running && !muted.contains(row.event) {
            if existing.contains(row.event) && !showing.contains(row.messageID) { continue }
            center.upsert(id: row.messageID, kind: row.phase == .ended ? .done : .waiting,
                          source: "DSH · \(row.workspace)", text: row.title, session: row)
        }
        onChange?()
    }

    func disconnect() {
        send = nil
        guard connected else { return }
        connected = false
        let showing = Set(center.messages.map(\.id))
        for row in sessions where row.phase != .running {
            if row.phase == .ended || !showing.contains(row.messageID) { muted.insert(row.event) }
            center.dismiss(id: row.messageID)
        }
        sessions = []
        if pending != nil { finish(opened: false) }
        onChange?()
    }

    func open(_ id: String) {
        guard pending == nil else { return }
        guard connected, let send, let row = sessions.first(where: { $0.id == id }) else {
            onOpenFailed?()
            return
        }
        let item = SessionOpen(id: id, request: UUID())
        pending = (item.request, row.messageID)
        timeout = Task { [weak self] in
            do {
                try await Task.sleep(for: .milliseconds(350))
                guard self?.pending?.request == item.request else { return }
                self?.openingID = item.id
                self?.onChange?()
                try await Task.sleep(for: .milliseconds(4650))
            } catch { return }
            if self?.pending?.request == item.request { self?.finish(opened: false) }
        }
        send(item)
    }

    private func finish(opened: Bool) {
        guard let item = pending else { return }
        pending = nil
        timeout?.cancel()
        timeout = nil
        if openingID != nil {
            openingID = nil
            onChange?()
        }
        guard opened else { onOpenFailed?(); return }
        // A new question may have arrived in the same session while the click was in flight.
        center.dismiss(id: item.messageID)
        onOpened?()
    }
}
