import CryptoKit
import Darwin
import Foundation
import Security

// Only the signed inspection response may carry task context. Decode the
// individual fields so an extra field never travels on to the model.
struct ApprovalReport: Decodable {
    struct Summary: Codable {
        let kind: String
        let action: String?
        let stage: String?
        let referred: Bool?
        let task: String?
        let operation: String?
        let workspace: String?
        let justification: String?
        let recent: [String]?
        var adviceOnly: Bool?
        var reason: String?

        private static func validName(_ name: String) -> Bool {
            (1...100).contains(name.utf8.count) && name.utf8.allSatisfy {
                (65...90).contains($0) || (97...122).contains($0) || (48...57).contains($0) || [45, 46, 95].contains($0)
            }
        }

        var title: String {
            guard Self.validName(kind), stage != nil else { return "工具请求" }
            let tool = kind + (action.flatMap { Self.validName($0) ? " · \($0)" : nil } ?? "")
            switch stage {
            case "pre": return "\(tool)（执行前）"
            case "execute": return "\(tool)（执行中）"
            default: return tool
            }
        }

        var localReason: String? {
            guard let reason, !reason.isEmpty, reason.utf8.count <= 256,
                  reason.rangeOfCharacter(from: .controlCharacters.union(.newlines)) == nil else { return nil }
            return reason
        }

        var requiresHuman: String? {
            if referred != false { return localReason ?? "DSH 原生审核转交" }
            if adviceOnly != false || reason != nil { return localReason ?? "操作风险无法在本机核实" }
            if task?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty != false { return "缺少本轮用户指令" }
            return nil
        }

        var modelInput: String? {
            guard Self.validName(kind), action.map(Self.validName) != false,
                  stage == "pre" || stage == "execute", referred != nil, adviceOnly != nil,
                  let task, task.utf8.count <= 3000, let operation, operation.utf8.count <= 3000,
                  !operation.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  (workspace?.utf8.count ?? 0) <= 256, (justification?.utf8.count ?? 0) <= 900,
                  (recent?.count ?? 0) <= 6, recent?.allSatisfy(Self.validName) != false else { return nil }
            var summary = self
            summary.adviceOnly = nil
            summary.reason = nil // local eligibility is not a model decision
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
        let thresholds: DSHThresholds
        let command: SessionCommand
        let deadline = ContinuousClock.now.advanced(by: .seconds(11))
        var timer: Task<Void, Never>?
        var work: Task<Void, Never>?
        var note: String?
        var title = "工具请求"
        var result: DSHScore?
        var awaitingReceipt = false
        var finished = false
        init(_ row: DSHSession, _ mode: ApprovalMode, _ thresholds: DSHThresholds) {
            self.mode = mode
            self.thresholds = thresholds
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
        revoke()
        for check in checks.values {
            cancel(check, "DSH 审批设置已更改")
            check.note = nil
        }
        onChange?()
    }

    func disconnect() {
        send = nil
        revoke()
        for check in checks.values { cancel(check, "DSH 已断开") }
        checks.removeAll()
    }

    func present(_ session: AgentSession) -> AgentSession {
        var row = session
        let check = checks[row.event]
        row.holdingReminder = check?.mode == .auto && check?.finished == false
        row.approvalNote = check?.note
        return row
    }

    func receive(_ snapshot: SessionSnapshot, newConnection: Bool = false) {
        let report = snapshot.supportsScoring ? snapshot.review : nil
        if let report, let submitted = report.submitted,
            let check = checks.values.first(where: { $0.command.request == report.request }),
            !check.finished, check.awaitingReceipt {
            if submitted { finish(check, "已提交单次批准") }
            else { manual(check, "审批已变更或无法提交，请回到 DSH 核对。") }
        }
        let rows = snapshot.sessions.filter { snapshot.supportsScoring && $0.phase == .approval && $0.reviewable == true }
        let live = Dictionary(uniqueKeysWithValues: rows.map { ($0.event, $0.id) })
        checks = checks.filter { event, check in
            if live[event] == check.command.id { return true }
            cancel(check, "原生请求已结束或已变更")
            return false
        }
        guard let send else { return }
        for row in rows where checks[row.event] == nil {
            let check = Check(row, settings.mode(for: .dsh), settings.dshThresholds)
            checks[row.event] = check
            // An initial snapshot can replay an old request, even one first
            // presented while Pet was off. Never newly authorize that prompt.
            guard !newConnection, check.mode != .off else { check.stop(); continue }
            guard checks.values.lazy.filter({ !$0.finished }).prefix(5).count <= 4 else {
                manual(check, "同时等待的请求过多，请人工审批。")
                continue
            }
            do {
                send(try signed(check.command))
                timeout(check, after: .seconds(2))
            } catch {
                manual(check, "无法签署上下文请求，请人工审批。")
            }
        }
        guard let report, let check = checks.values.first(where: { $0.command.request == report.request }),
              !check.finished, check.work == nil, let summary = report.summary else { return }
        check.title = summary.title
        guard let ask = report.ask, let input = summary.modelInput else {
            manual(check, summary.localReason ?? "无法核实当前审批请求，请人工审批。")
            return
        }
        timeout(check, after: .seconds(9))
        check.work = Task { [weak self, weak check] in
            guard let self, let check, !check.finished, !Task.isCancelled else { return }
            do {
                let score = try await settings.scoreDSH(summary: input)
                guard !Task.isCancelled, !check.finished, settings.mode(for: .dsh) == check.mode else { return }
                check.result = score
                let holds = [score.holdReason(check.thresholds), summary.requiresHuman].compactMap { $0 }
                if !holds.isEmpty {
                    manual(check, "需人工审批 · " + holds.joined(separator: "；"))
                } else if check.mode == .suggest {
                    manual(check, "AI 建议通过 · 未代批")
                } else if check.mode == .auto && ContinuousClock.now < check.deadline {
                    let command = try signed(check.command, ask: ask)
                    check.awaitingReceipt = true
                    timeout(check, after: .seconds(2))
                    send(command)
                    return
                } else {
                    manual(check, "审批已超时，未代批。")
                }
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
            let message = check.awaitingReceipt ? "未收到批准回执，请在 DSH 核对。" :
                (check.work == nil ? "本机核验超时，请人工审批。" : "评分超时，请人工审批。")
            manual(check, message)
            onChange?()
        }
    }

    private func cancel(_ check: Check, _ reason: String) {
        guard !check.finished else { return }
        let status = check.awaitingReceipt ? "未收到批准回执，请在 DSH 核对" : "已停止处理"
        finish(check, "\(reason)，\(status)。")
    }

    private func manual(_ check: Check, _ message: String) {
        check.note = message + (check.result.map { " · \($0.totalText) 分" } ?? "")
        finish(check, message)
    }

    private func finish(_ check: Check, _ message: String) {
        check.stop()
        let mode = check.mode == .auto ? "自动" : "建议"
        let details = check.result.map { "\n\($0.record)\n当时阈值：\(check.thresholds.summary)" }
            ?? (check.work == nil ? " · 未调用模型" : " · 无有效评分")
        settings.record("DSH · \(check.title) · \(mode)模式 · \(message)\(details)",
                        suggestion: check.mode == .suggest && check.result != nil)
    }

    // The private key never leaves this process. The public key lives outside
    // the Unix socket directory and changes on every settings/connection epoch.
    private func signed(_ input: SessionCommand, ask: UUID? = nil) throws -> SessionCommand {
        let mode = settings.mode(for: .dsh)
        guard let event = input.event, mode != .off, ask == nil || mode == .auto else { throw ApprovalModelError.disabled }
        let signer = key ?? Curve25519.Signing.PrivateKey()
        if key == nil {
            try FileManager.default.createDirectory(at: keyFile.deletingLastPathComponent(), withIntermediateDirectories: true,
                                                   attributes: [.posixPermissions: 0o700])
            try signer.publicKey.rawRepresentation.write(to: keyFile, options: .atomic)
            key = signer
        }
        let expires = Int64(Date.now.timeIntervalSince1970 * 1000) + 1500
        let payload = ask.map { "pet-once:\(input.request):\(event):\($0):\(expires)" }
            ?? "pet-inspect:\(input.request):\(event):\(expires)"
        let proof = try signer.signature(for: Data(payload.lowercased().utf8)).base64EncodedString()
        var command = input
        command.expires = expires
        if ask == nil { command.inspectProof = proof } else { command.signature = proof }
        return command
    }

    private func revoke() {
        guard key != nil else { return }
        key = nil
        try? Data().write(to: keyFile, options: .atomic)
    }
}
