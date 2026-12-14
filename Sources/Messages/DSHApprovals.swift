import CryptoKit
import Darwin
import Foundation
import Security

// A closed, non-textual summary rather than the original call, paths or chat.
struct ApprovalReport: Decodable {
    struct Summary: Codable {
        let kind: String
        let referred: Bool?
        let area: String?
        let ext: String?
        let offset: Int?
        let limit: Int?
        var adviceOnly: Bool?

        var modelInput: String? {
            guard referred != nil, adviceOnly != nil else { return nil }
            switch kind {
            case "read":
                guard offset != nil, limit != nil,
                      HookReview.Summary(kind: kind, area: area, ext: ext, offset: offset, limit: limit).valid else { return nil }
            case "job_list", "list_agents":
                guard area == nil, ext == nil, offset == nil, limit == nil else { return nil }
            default: return nil
            }
            var summary = self
            summary.adviceOnly = nil // local eligibility is not a model decision
            guard let data = try? JSONEncoder().encode(summary) else { return nil }
            return String(decoding: data, as: UTF8.self)
        }
    }

    let request: UUID
    let ask: UUID?
    let summary: Summary?
    let submitted: Bool?
}

@MainActor
final class DSHApprovals {
    // The general notification channel accepts same-user clients. Only a
    // signed DSH desktop host may request a model call or a decision.
    nonisolated static func trustedPeer(_ fd: Int32) -> Bool {
        var pid: pid_t = 0
        var size = socklen_t(MemoryLayout.size(ofValue: pid))
        guard getsockopt(fd, SOL_LOCAL, LOCAL_PEERPID, &pid, &size) == 0, pid > 0 else { return false }
        let attributes = [kSecGuestAttributePid as String: NSNumber(value: pid)] as CFDictionary
        let requirement = "anchor apple generic and certificate leaf[subject.OU] = \"NAN929V4UM\" and (identifier \"com.deepseek.dsh\" or identifier \"com.deepseek.dsh.helper\")"
        var code: SecCode?
        var rule: SecRequirement?
        guard SecCodeCopyGuestWithAttributes(nil, attributes, [], &code) == errSecSuccess, let code,
              SecRequirementCreateWithString(requirement as CFString, [], &rule) == errSecSuccess, let rule else { return false }
        return SecCodeCheckValidity(code, [], rule) == errSecSuccess
    }

    private final class Check {
        let mode: ApprovalMode
        let command: SessionCommand
        let deadline = ContinuousClock.now.advanced(by: .seconds(11))
        var timer: Task<Void, Never>?
        var work: Task<Void, Never>?
        var note: String?
        var submittedReason: String?
        var finished = false
        init(_ row: DSHSession, _ mode: ApprovalMode) {
            self.mode = mode
            command = SessionCommand(id: row.id, request: UUID(), event: row.event)
        }
        func stop() {
            finished = true
            timer?.cancel()
            work?.cancel()
        }
        deinit { stop() }
    }

    private let settings: ApprovalSettings
    var send: ((SessionCommand) -> Void)?
    var onChange: (() -> Void)?
    private var checks: [UUID: Check] = [:]
    private var key: Curve25519.Signing.PrivateKey?
    private let keyFile: URL

    init(settings: ApprovalSettings, keyFile: URL = URL.applicationSupportDirectory.appending(path: "local.pet.desktop/approval.pub")) {
        self.settings = settings
        self.keyFile = keyFile
    }

    func settingsChanged() {
        // Never upgrade a suggestion or revisit an existing prompt when
        // the user later enables automatic approval.
        for check in checks.values { check.stop(); check.note = nil }
        revoke()
        onChange?()
    }

    func disconnect() {
        send = nil
        checks.values.forEach { $0.stop() }
        checks.removeAll()
        revoke()
    }

    func present(_ session: AgentSession) -> AgentSession {
        var row = session
        let check = checks[row.event]
        row.holdingReminder = check?.mode == .auto && check?.finished == false
        row.approvalNote = check?.note
        return row
    }

    func receive(_ snapshot: SessionSnapshot, newConnection: Bool = false) {
        let report = snapshot.review
        if let report, let submitted = report.submitted,
           let check = checks.values.first(where: { $0.command.request == report.request }),
           !check.finished, let reason = check.submittedReason {
            check.stop()
            if submitted { settings.record("DSH · 已提交单次批准 · \(reason)") }
            else { manual(check, "审批已变更或无法提交，请回到 DSH 核对。") }
        }
        let rows = snapshot.sessions.filter { snapshot.reviewProtocol == 1 && $0.phase == .approval && $0.reviewable == true }
        let live = Dictionary(uniqueKeysWithValues: rows.map { ($0.event, $0.id) })
        checks = checks.filter { event, check in
            if live[event] == check.command.id { return true }
            check.stop()
            return false
        }
        guard let send else { return }
        for row in rows where checks[row.event] == nil {
            let check = Check(row, settings.mode(for: .dsh))
            checks[row.event] = check
            // An initial snapshot can replay an old request, even one first
            // presented while Pet was off. Never newly authorize that prompt.
            guard !newConnection, check.mode != .off else { check.stop(); continue }
            guard checks.values.lazy.filter({ !$0.finished }).prefix(5).count <= 4 else {
                manual(check, "同时等待的请求过多，请人工审批。")
                continue
            }
            send(check.command)
            timeout(check, after: .seconds(2))
        }
        guard let report, let check = checks.values.first(where: { $0.command.request == report.request }),
              !check.finished, check.work == nil, let summary = report.summary else { return }
        guard let ask = report.ask, let input = summary.modelInput else {
            manual(check, "非白名单操作或无法安全核验，请人工审批。")
            return
        }
        timeout(check, after: .seconds(9))
        check.work = Task { [weak self, weak check] in
            guard let self, let check, !check.finished, !Task.isCancelled else { return }
            do {
                let verdict = try await settings.review(summary: input)
                guard !Task.isCancelled, !check.finished, settings.mode(for: .dsh) == check.mode else { return }
                let reason = "\(summary.kind) · \(verdict.reason)"
                if check.mode == .auto && verdict.allow && summary.adviceOnly == false && ContinuousClock.now < check.deadline {
                    let command = try signed(check.command, ask: ask)
                    check.submittedReason = reason
                    timeout(check, after: .seconds(2))
                    send(command)
                    return
                }
                let label = summary.adviceOnly == true ? "原生审核转交，需人工审批" :
                    (verdict.allow && check.mode == .suggest ? "AI 建议通过" : "请人工审批")
                manual(check, "\(label) · \(reason)")
            } catch {
                guard !Task.isCancelled, !check.finished else { return }
                let reason = (error as? ApprovalModelError)?.errorDescription ?? "无法核验本机授权，请人工审批。"
                manual(check, reason)
            }
            onChange?()
        }
    }

    private func timeout(_ check: Check, after delay: Duration) {
        check.timer?.cancel()
        check.timer = Task { [weak self, weak check] in
            do { try await Task.sleep(for: delay) } catch { return }
            guard let self, let check, !Task.isCancelled, !check.finished else { return }
            manual(check, "辅助审批超时，请回到 DSH 核对。")
            onChange?()
        }
    }

    private func manual(_ check: Check, _ message: String) {
        check.stop()
        check.note = message
        settings.record("DSH · \(message)")
    }

    // The private key never leaves this process. The public key lives outside
    // the Unix socket directory and changes on every settings/connection epoch.
    private func signed(_ input: SessionCommand, ask: UUID) throws -> SessionCommand {
        guard let event = input.event, settings.mode(for: .dsh) == .auto else { throw ApprovalModelError.disabled }
        let signer = key ?? Curve25519.Signing.PrivateKey()
        if key == nil {
            try FileManager.default.createDirectory(at: keyFile.deletingLastPathComponent(), withIntermediateDirectories: true,
                                                   attributes: [.posixPermissions: 0o700])
            try signer.publicKey.rawRepresentation.write(to: keyFile, options: .atomic)
            key = signer
        }
        let expires = Int64(Date.now.timeIntervalSince1970 * 1000) + 1500
        let payload = "pet-once:\(input.request):\(event):\(ask):\(expires)".lowercased()
        var grant = input
        grant.expires = expires
        grant.signature = try signer.signature(for: Data(payload.utf8)).base64EncodedString()
        return grant
    }

    private func revoke() {
        guard key != nil else { return }
        key = nil
        try? Data().write(to: keyFile, options: .atomic)
    }
}
