import Foundation

enum SessionPhase: String, Codable, CaseIterable {
    case approval, question, running, ended
}

enum SessionSource: String, Hashable, CaseIterable {
    // Declaration order breaks ties between sessions in the same phase.
    case dsh, codex, antigravity

    var displayName: String {
        switch self {
        case .dsh: "DSH"
        case .codex: "Codex"
        case .antigravity: "Antigravity"
        }
    }
}

struct SessionKey: Hashable {
    let source: SessionSource
    let id: String
}

struct AgentSession: Equatable {
    let source: SessionSource
    let id: String
    let workspace: String
    let title: String
    let phase: SessionPhase
    let event: UUID

    var key: SessionKey { SessionKey(source: source, id: id) }
    var messageID: String { "pet.\(source.rawValue).\(event.uuidString)" }
    var contextLabel: String {
        let name = (workspace as NSString).lastPathComponent
        return "\(source.displayName) · \(name.isEmpty ? "未分组" : name)"
    }
}

// Wire types for the DSH plugin. Neither the snapshot nor the open request carries a source.
struct DSHSession: Equatable, Codable {
    let id: String
    let workspace: String
    let title: String
    let phase: SessionPhase
    // Changes for a new question, even when the phase and title are unchanged.
    let event: UUID

    var agentSession: AgentSession {
        AgentSession(source: .dsh, id: id, workspace: workspace, title: title, phase: phase, event: event)
    }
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
    private var mutedDSH: Set<UUID> = []
    private var pendingDSH: (request: UUID, row: AgentSession)?
    private var pendingDesktopOpens: [SessionSource: UUID] = [:]
    private var dshTimeout: Task<Void, Never>?
    private(set) var sessions: [AgentSession] = []
    private(set) var connected = false
    private(set) var openingKeys: Set<SessionKey> = []
    lazy var codex = CodexSessions { [weak self] rows in self?.replace(.codex, with: rows) }
    lazy var antigravity = AntigravitySessions { [weak self] rows in self?.replace(.antigravity, with: rows) }
    var onChange: (() -> Void)?
    var onOpened: ((SessionSource) -> Void)?
    var onOpenFailed: ((SessionSource) -> Void)?
    var send: ((SessionOpen) -> Void)?
    var openCodex: ((URL, @escaping (Bool) -> Void) -> Void)?
    var openAntigravity: ((@escaping (Bool) -> Void) -> Void)?

    init(center: MessageCenter) { self.center = center }

    func receive(_ snapshot: SessionSnapshot) {
        if let receipt = snapshot.receipt, pendingDSH?.request == receipt.request {
            finishDSH(opened: receipt.opened)
        }
        let reconnecting = !connected
        connected = true
        mutedDSH.formIntersection(snapshot.sessions.map(\.event))
        replace(.dsh, with: snapshot.sessions.map(\.agentSession), notify: reconnecting)
    }

    private func replace(_ source: SessionSource, with rows: [AgentSession], notify: Bool = false) {
        var bySource = Dictionary(grouping: sessions, by: \.source)
        bySource[source] = rows.filter { $0.source == source }
        let merged = SessionSource.allCases.flatMap { bySource[$0, default: []] }
        let next = SessionPhase.allCases.flatMap { phase in merged.filter { $0.phase == phase } }
        guard next != sessions || notify else { return }
        let previous = sessions.filter { $0.source == source && $0.phase != .running }
        sessions = next
        let reminders = next.filter { $0.source == source && $0.phase != .running }
        let live = Set(reminders.map(\.messageID))
        for old in previous where !live.contains(old.messageID) {
            center.dismiss(id: old.messageID)
        }
        // Dismissing or expiring a bubble leaves the row in the list. Metadata
        // refreshes and updates from other sources must not revive it.
        let showing = Set(center.messages.map(\.id))
        let existing = Set(previous.map(\.messageID))
        for row in reminders {
            if source == .dsh && mutedDSH.contains(row.event) { continue }
            if existing.contains(row.messageID) && !showing.contains(row.messageID) { continue }
            center.upsert(id: row.messageID, kind: row.phase == .ended ? .done : .waiting,
                          source: row.contextLabel, text: row.title, session: row)
        }
        onChange?()
    }

    func disconnect() {
        send = nil
        guard connected else { return }
        connected = false
        let removed = sessions.filter { $0.source == .dsh }
        sessions.removeAll { $0.source == .dsh }
        let showing = Set(center.messages.map(\.id))
        for row in removed where row.phase != .running {
            if row.phase == .ended || !showing.contains(row.messageID) { mutedDSH.insert(row.event) }
            center.dismiss(id: row.messageID)
        }
        if pendingDSH != nil { finishDSH(opened: false) }
        onChange?()
    }

    func open(_ row: AgentSession) {
        guard let current = sessions.first(where: { $0.key == row.key && $0.event == row.event }) else {
            onOpenFailed?(row.source)
            return
        }
        switch current.source {
        case .dsh: openDSH(current)
        case .codex: openDesktop(current, using: codexLauncher(for: current.id))
        case .antigravity: openDesktop(current, using: openAntigravity)
        }
    }

    private func openDSH(_ row: AgentSession) {
        guard pendingDSH == nil else { return }
        guard connected, let send else {
            onOpenFailed?(.dsh)
            return
        }
        let item = SessionOpen(id: row.id, request: UUID())
        pendingDSH = (item.request, row)
        dshTimeout = Task { [weak self] in
            do {
                try await Task.sleep(for: .milliseconds(350))
                guard self?.pendingDSH?.request == item.request else { return }
                self?.setOpening(row.key, true)
                try await Task.sleep(for: .milliseconds(4650))
            } catch { return }
            if self?.pendingDSH?.request == item.request { self?.finishDSH(opened: false) }
        }
        send(item)
    }

    private func finishDSH(opened: Bool) {
        guard let item = pendingDSH else { return }
        pendingDSH = nil
        dshTimeout?.cancel()
        dshTimeout = nil
        setOpening(item.row.key, false)
        guard opened else { onOpenFailed?(.dsh); return }
        center.dismiss(id: item.row.messageID)
        onOpened?(.dsh)
    }

    private func codexLauncher(for id: String) -> ((@escaping (Bool) -> Void) -> Void)? {
        guard let openCodex, CodexEvent.isValidSessionID(id),
              let url = URL(string: "codex://threads/\(id)") else { return nil }
        return { openCodex(url, $0) }
    }

    private func openDesktop(_ row: AgentSession, using launch: ((@escaping (Bool) -> Void) -> Void)?) {
        let source = row.source
        guard pendingDesktopOpens[source] == nil else { return }
        guard let launch else { onOpenFailed?(source); return }
        let request = UUID()
        pendingDesktopOpens[source] = request
        setOpening(row.key, true)
        launch { [weak self] opened in
            guard let self, self.pendingDesktopOpens[source] == request else { return }
            self.pendingDesktopOpens[source] = nil
            self.setOpening(row.key, false)
            guard opened else { self.onOpenFailed?(source); return }
            // Only acknowledge the event the user clicked, not a newer event in the same session.
            self.center.dismiss(id: row.messageID)
            switch source {
            case .codex: self.codex.opened(id: row.id, event: row.event)
            case .antigravity: self.antigravity.opened(id: row.id, event: row.event)
            case .dsh: break
            }
            self.onOpened?(source)
        }
    }

    private func setOpening(_ key: SessionKey, _ opening: Bool) {
        let changed = opening ? openingKeys.insert(key).inserted : openingKeys.remove(key) != nil
        if changed { onChange?() }
    }
}
