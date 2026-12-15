import AppKit

private extension ApprovalMode {
    var title: String {
        switch self {
        case .off: "关闭"
        case .suggest: "仅提供建议"
        case .auto: "自动审批"
        }
    }
}

@MainActor
final class ApprovalSettings {
    private static let defaultsKey = "Pet.approvalSettings"
    private let defaults: UserDefaults
    private var preferences: ApprovalPreferences
    private var generations: [SessionSource: Int] = [:]
    private var entries: [String] = []
    private var latestDSHSuggestion: String?
    private var testTask: Task<Void, Never>?
    private var panel: ApprovalWindow?
    var onChange: ((Set<SessionSource>) -> Void)?
    enum Connection: String {
        case offline = "未连接 · 请打开 DSH 桌面版并启用鲸鱼娘插件"
        case reminders = "仅会话提醒 · 请检查桌面版和插件版本"
        case ready = "审批通道已连接"
    }
    var connection = Connection.offline {
        didSet { if oldValue != connection { refreshStatus() } }
    }

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        preferences = ApprovalPreferences(defaults.dictionary(forKey: Self.defaultsKey))
    }

    private func refreshStatus() {
        panel?.showEffectiveModes(preferences, connection: connection.rawValue, hasSuggestion: latestDSHSuggestion != nil)
    }

    private func makePanel() -> ApprovalWindow {
        let panel = ApprovalWindow()
        panel.onMode = { [weak self] source, mode in self?.selectMode(mode, for: source) }
        panel.onSave = { [weak self] in self?.save() }
        panel.onTest = { [weak self] in self?.test() }
        panel.onConnectionEdit = { [weak self] in self?.cancelTest() }
        panel.onClose = { [weak self] in self?.cancelTest() }
        return panel
    }

    func show() {
        let panel = panel ?? makePanel()
        self.panel = panel
        if !panel.isOpen {
            panel.load(preferences)
            refreshStatus()
            panel.showRecords(entries)
        }
        panel.open()
    }

    func mode(for source: SessionSource) -> ApprovalMode {
        source == .dsh ? preferences.dshMode : preferences[source].mode
    }

    var dshThresholds: DSHThresholds { preferences.dshThresholds }

    func integrationRemoved(_ source: SessionSource) {
        // A running client can keep invoking cached handlers until it reloads.
        // Removing its integration also revokes any pending confirmation sheet.
        panel?.cancelConfirmation()
        panel?.select(.off, for: source)
        selectMode(.off, for: source)
    }

    func record(_ text: String, suggestion: Bool = false) {
        let time = Date.now.formatted(.dateTime.month().day().hour().minute().second())
        let clean = Self.cleanRecord(text)
        let entry = time + "  " + clean
        entries.insert(entry, at: 0)
        if entries.count > 40 { entries.removeLast() }
        if suggestion, mode(for: .dsh) == .suggest, !clean.isEmpty {
            let first = latestDSHSuggestion == nil
            latestDSHSuggestion = entry
            if first { refreshStatus() }
        }
        if let panel, panel.isOpen { panel.showRecords(entries) }
    }

    private static func cleanRecord(_ text: String) -> String {
        let prefix = text.unicodeScalars.prefix(721)
        let clean = String(prefix.prefix(720)).replacingOccurrences(of: "\r\n", with: "\n").unicodeScalars.map { scalar in
            if scalar == "\n" { return "\n" }
            if scalar.properties.isDefaultIgnorableCodePoint { return "" }
            if CharacterSet.controlCharacters.contains(scalar) || CharacterSet.newlines.contains(scalar) { return " " }
            return String(scalar)
        }.joined().trimmingCharacters(in: .whitespacesAndNewlines)
        return prefix.count > 720 ? clean + "…" : clean
    }

    func scoreDSH(summary: String) async throws -> DSHScore {
        try await withModel(for: .dsh) { endpoint, model, key, restrictions in
            try await ApprovalModel.score(endpoint: endpoint, model: model, key: key,
                                          restrictions: restrictions, summary: summary)
        }
    }

    func review(summary: String, for source: SessionSource) async throws -> ApprovalVerdict {
        guard source != .dsh else { throw ApprovalModelError.disabled }
        return try await withModel(for: source) { endpoint, model, key, restrictions in
            try await ApprovalModel.review(endpoint: endpoint, model: model, key: key,
                                           restrictions: restrictions, summary: summary, for: source)
        }
    }

    private func withModel<Result: Sendable>(
        for source: SessionSource,
        _ request: (ApprovalEndpoint, String, String?, String) async throws -> Result
    ) async throws -> Result {
        let saved = preferences, version = generations[source, default: 0]
        guard mode(for: source) != .off else { throw ApprovalModelError.disabled }
        try Task.checkCancellation()
        let endpoint = try ApprovalEndpoint(saved.model.address)
        var key: String?
        if let id = saved.model.keyID { key = try await ApprovalCredentialStore.read(id, endpoint: endpoint, interactive: false) }
        try Task.checkCancellation()
        guard generations[source, default: 0] == version else { throw ApprovalModelError.disabled }
        let result = try await request(endpoint, saved.model.name, key, saved[source].restrictions)
        try Task.checkCancellation()
        guard generations[source, default: 0] == version else { throw ApprovalModelError.disabled }
        return result
    }

    private func publish(_ next: ApprovalPreferences) {
        let sources = SessionSource.allCases
        let changed = Set(next.model == preferences.model ? sources.filter { next.differs(from: preferences, for: $0) } : sources)
        guard !changed.isEmpty else { return }
        preferences = next
        defaults.set(next.dictionary, forKey: Self.defaultsKey)
        for source in changed { generations[source, default: 0] &+= 1 }
        if changed.contains(.dsh) { latestDSHSuggestion = nil }
        refreshStatus()
        onChange?(changed)
    }

    private func selectMode(_ mode: ApprovalMode, for source: SessionSource) {
        cancelTest()
        if source == .dsh { selectDSHMode(mode); return }
        let previous = preferences[source].mode
        guard mode != previous else { panel?.showStatus(""); return }
        guard mode == .off || (mode == .suggest && previous == .auto) else {
            panel?.showStatus("\(source.displayName) 的模式更改尚未生效，请保存。")
            return
        }
        var next = preferences
        next[source].mode = mode
        publish(next)
        panel?.showStatus("\(source.displayName) 已切换为「\(mode.title)」。其他编辑仍需保存。")
    }

    private func selectDSHMode(_ mode: ApprovalMode) {
        let previous = preferences.dshMode
        if mode == .off || (mode == .suggest && previous == .auto) {
            var next = preferences
            if mode == .off { next.revokeDSH() } else { next[.dsh].mode = .suggest }
            publish(next)
            panel?.showStatus(mode == .off ? "DSH 已停止共享。已发送的内容和已提交的批准无法收回。" : "DSH 已停止代批，仍会向模型发送摘要获取建议。")
            return
        }
        guard let panel, mode != previous, mode != .auto || previous == .suggest else { return }
        let suggestion = latestDSHSuggestion
        if mode == .auto && suggestion == nil {
            panel.showStatus("先让一个新请求得到评分，再启用代批。", error: true)
            return
        }
        let draft = panel.draft()
        guard draft.source == .dsh else { return }
        let saved = preferences
        do {
            let destination = DSHContextConsent(address: try ApprovalEndpoint(draft.address).base.absoluteString, model: draft.model)
            guard let thresholds = draft.dshThresholds, thresholds.valid else { throw DSHSettingsError.thresholds }
            guard destination.matches(saved.model), draft.key.isEmpty, !draft.forgetKey,
                  draft.restrictions == saved[.dsh].restrictions, thresholds == saved.dshThresholds else {
                panel.showStatus("请先保存 DSH 设置和共用模型，再开启此模式。", error: true)
                return
            }
            try saved.model.validateForDSH()
            let generation = generations[.dsh, default: 0]
            panel.confirmDSH(mode, destination: destination, thresholds: thresholds, suggestion: suggestion) { [weak self] in
                guard let self, generations[.dsh, default: 0] == generation, preferences.dshMode == previous else { return }
                var next = preferences
                if mode == .suggest { next.dshConsent = destination }
                next[.dsh].mode = mode
                publish(next)
                self.panel?.showStatus(mode == .suggest ? "DSH 评分建议已开启，不会代批。" : "DSH 自动审批已启用。后续符合条件的新请求将逐次批准。")
            }
        } catch {
            report(error)
        }
    }

    private func save() {
        guard let panel else { return }
        cancelTest()
        let draft = panel.draft()
        do {
            let endpoint = try draft.address.isEmpty ? nil : ApprovalEndpoint(draft.address)
            try ApprovalModel.validateRestrictions(draft.restrictions)
            if !draft.key.isEmpty {
                guard endpoint != nil else { throw ApprovalModelError.address }
                try ApprovalModel.validateKey(draft.key)
            }
            var next = preferences
            next[draft.source].restrictions = draft.restrictions
            if draft.source == .dsh {
                guard let thresholds = draft.dshThresholds else { throw DSHSettingsError.thresholds }
                next.dshThresholds = thresholds
            } else {
                next[draft.source].mode = draft.mode
            }
            next.model = ApprovalModelPreferences(address: endpoint?.base.absoluteString ?? "", name: draft.model,
                                                  keyID: reusableKeyID(draft, endpoint: endpoint))
            let modelChanged = next.model != preferences.model || !draft.key.isEmpty
            next.restrictDSH(afterEditing: preferences, modelChanged: modelChanged)
            let sources = SessionSource.allCases
            let active = sources.contains { next[$0].mode != .off }
            if active, endpoint == nil { throw ApprovalModelError.address }
            if active || !draft.model.isEmpty { try ApprovalModel.validateModel(draft.model) }
            if active, endpoint?.isLoopback == false, next.model.keyID == nil, draft.key.isEmpty {
                throw ApprovalModelError.keyRequired
            }
            let automatic = sources.filter { $0 != .dsh && next[$0].mode == .auto && (modelChanged || next[$0] != preferences[$0]) }
            let apply: () -> Void = { [weak self] in self?.apply(next, draft: draft, endpoint: endpoint) }
            if automatic.isEmpty {
                apply()
            } else {
                panel.confirmAutomatic(automatic, source: draft.source, previous: preferences[draft.source].mode, apply)
            }
        } catch {
            report(error)
        }
    }

    private func apply(_ candidate: ApprovalPreferences, draft: ApprovalDraft, endpoint: ApprovalEndpoint?) {
        var next = candidate
        var newID: UUID?
        do {
            if !draft.key.isEmpty, let endpoint {
                newID = try ApprovalCredentialStore.add(draft.key, endpoint: endpoint)
                next.model.keyID = newID
            }
            if let oldID = preferences.model.keyID, oldID != next.model.keyID { try ApprovalCredentialStore.remove(oldID) }
            let revokedDSH = preferences.dshConsent != nil && next.dshConsent == nil
            let loweredDSH = preferences.dshMode == .auto && next.dshMode == .suggest
            publish(next)
            panel?.showSaved(next, for: draft.source)
            let status = if revokedDSH { "已保存；模型服务或名称已变更，DSH 评分已关闭，请重新授权。" }
                else if loweredDSH { "已保存；阈值、规则或凭据已变更，DSH 已降为建议。" }
                else { "已保存 \(draft.source.displayName) 设置和共用模型。" }
            panel?.showStatus(status)
        } catch {
            if let newID { try? ApprovalCredentialStore.remove(newID) }
            report(error)
        }
    }

    private func test() {
        guard let panel else { return }
        cancelTest()
        let draft = panel.draft()
        do {
            let endpoint = try ApprovalEndpoint(draft.address)
            try ApprovalModel.validateModel(draft.model)
            let savedID = reusableKeyID(draft, endpoint: endpoint)
            panel.setTesting(true)
            panel.showStatus("正在测试模型连接…")
            testTask = Task { [weak self] in
                guard let self else { return }
                do {
                    var key: String? = draft.key.isEmpty ? nil : draft.key
                    if let savedID {
                        key = try await ApprovalCredentialStore.read(savedID, endpoint: endpoint, interactive: true)
                    }
                    try await ApprovalModel.test(endpoint: endpoint, model: draft.model, key: key)
                    if !Task.isCancelled { panel.showStatus("模型连接成功。测试不保存设置，也不会提交审批。") }
                } catch {
                    if !Task.isCancelled { report(error) }
                }
                if !Task.isCancelled {
                    testTask = nil
                    panel.setTesting(false)
                }
            }
        } catch {
            report(error)
        }
    }

    private func cancelTest() {
        guard let testTask else { return }
        testTask.cancel()
        self.testTask = nil
        panel?.setTesting(false)
        panel?.showStatus("")
    }

    private func reusableKeyID(_ draft: ApprovalDraft, endpoint: ApprovalEndpoint?) -> UUID? {
        guard !draft.forgetKey, draft.key.isEmpty, endpoint?.base.absoluteString == preferences.model.address else { return nil }
        return preferences.model.keyID
    }

    private func report(_ error: Error) {
        let message = (error as? ApprovalModelError)?.errorDescription ?? (error as? DSHSettingsError)?.errorDescription
        panel?.showStatus(message ?? "操作失败，请重试。", error: true)
    }
}

private enum DSHSettingsError: LocalizedError {
    case thresholds

    var errorDescription: String? { "DSH 的综合、安全、意图和置信度阈值都必须是 0–100 的整数。" }
}

private enum DSHThresholdField: String, CaseIterable {
    case total = "dshScoreTotal"
    case safety = "dshScoreSafety"
    case intent = "dshScoreIntent"
    case confidence = "dshScoreConfidence"

    var title: String {
        switch self {
        case .total: "综合"
        case .safety: "安全"
        case .intent: "意图"
        case .confidence: "置信度"
        }
    }

    var value: WritableKeyPath<DSHThresholds, Int> {
        switch self {
        case .total: \.total
        case .safety: \.safety
        case .intent: \.intent
        case .confidence: \.confidence
        }
    }

    static func parse(_ text: String?) -> Int? {
        guard let text, (1...3).contains(text.utf8.count), text.utf8.allSatisfy({ (48...57).contains($0) }),
              let value = Int(text), (0...100).contains(value) else { return nil }
        return value
    }
}

private struct ApprovalSourcePreferences: Equatable {
    var mode: ApprovalMode = .off
    var restrictions = ""
}

private struct ApprovalModelPreferences: Equatable {
    var address: String
    var name: String
    var keyID: UUID?

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.hasSameDestination(as: rhs) && lhs.keyID == rhs.keyID
    }

    func hasSameDestination(as other: Self) -> Bool {
        DSHContextConsent(address: address, model: name).matches(other)
    }

    func validateForDSH() throws {
        let endpoint = try ApprovalEndpoint(address)
        guard endpoint.base.absoluteString.utf8.elementsEqual(address.utf8) else { throw ApprovalModelError.address }
        try ApprovalModel.validateModel(name)
        if !endpoint.isLoopback && keyID == nil { throw ApprovalModelError.keyRequired }
    }
}

private struct DSHContextConsent: Equatable {
    let address: String
    let model: String

    func matches(_ other: ApprovalModelPreferences) -> Bool {
        // The provider can distinguish names and URL paths that Swift String considers equivalent.
        address.utf8.elementsEqual(other.address.utf8) && model.utf8.elementsEqual(other.name.utf8)
    }
}

private struct ApprovalPreferences {
    private static let dshModeKey = "dshScoringMode"
    private static let dshConsentAddressKey = "dshScoringConsentAddress"
    private static let dshConsentModelKey = "dshScoringConsentModel"
    var model: ApprovalModelPreferences
    private var sources: [SessionSource: ApprovalSourcePreferences] = [:]
    var dshThresholds = DSHThresholds()
    var dshConsent: DSHContextConsent?

    var dshMode: ApprovalMode {
        guard dshThresholds.valid, dshConsent?.matches(model) == true else { return .off }
        return self[.dsh].mode
    }

    mutating func revokeDSH() {
        self[.dsh].mode = .off
        dshConsent = nil
    }

    mutating func restrictDSH(afterEditing other: Self, modelChanged: Bool) {
        if !model.hasSameDestination(as: other.model) { revokeDSH() }
        else if dshMode == .auto && (modelChanged || differs(from: other, for: .dsh)) { self[.dsh].mode = .suggest }
    }

    func differs(from other: Self, for source: SessionSource) -> Bool {
        if self[source] != other[source] { return true }
        return source == .dsh && (dshThresholds != other.dshThresholds || dshConsent != other.dshConsent)
    }

    subscript(source: SessionSource) -> ApprovalSourcePreferences {
        get { sources[source, default: ApprovalSourcePreferences()] }
        set { sources[source] = newValue }
    }

    init(_ dictionary: [String: Any]?) {
        model = ApprovalModelPreferences(address: dictionary?["address"] as? String ?? "",
                                         name: dictionary?["model"] as? String ?? "",
                                         keyID: (dictionary?["keyID"] as? String).flatMap(UUID.init(uuidString:)))
        for source in SessionSource.allCases {
            let modeKey = source == .dsh ? Self.dshModeKey : source.rawValue + "Mode"
            let mode = (dictionary?[modeKey] as? String).flatMap(ApprovalMode.init(rawValue:)) ?? .off
            let restrictions = dictionary?[source.rawValue + "Restrictions"] as? String ?? ""
            self[source] = ApprovalSourcePreferences(mode: mode, restrictions: restrictions)
        }
        if let address = dictionary?[Self.dshConsentAddressKey] as? String, let model = dictionary?[Self.dshConsentModelKey] as? String {
            dshConsent = DSHContextConsent(address: address, model: model)
        }
        if self[.dsh].mode != .off || DSHThresholdField.allCases.contains(where: { dictionary?[$0.rawValue] != nil }) {
            for field in DSHThresholdField.allCases {
                // A partial or invalid stored set cannot authorize scoring.
                dshThresholds[keyPath: field.value] = DSHThresholdField.parse(dictionary?[field.rawValue] as? String) ?? -1
            }
        }
        if dshMode == .off || (try? model.validateForDSH()) == nil { revokeDSH() }
    }

    var dictionary: [String: String] {
        var storage = ["address": model.address, "model": model.name]
        storage["keyID"] = model.keyID?.uuidString
        for source in SessionSource.allCases {
            let modeKey = source == .dsh ? Self.dshModeKey : source.rawValue + "Mode"
            storage[modeKey] = self[source].mode.rawValue
            storage[source.rawValue + "Restrictions"] = self[source].restrictions
        }
        for field in DSHThresholdField.allCases { storage[field.rawValue] = String(dshThresholds[keyPath: field.value]) }
        storage[Self.dshConsentAddressKey] = dshConsent?.address
        storage[Self.dshConsentModelKey] = dshConsent?.model
        return storage
    }
}

private struct ApprovalDraft {
    let source: SessionSource
    let mode: ApprovalMode
    let address: String
    let model: String
    let key: String
    let forgetKey: Bool
    let restrictions: String
    let dshThresholds: DSHThresholds?
}

private final class ApprovalScrollContentView: NSView {
    override var isFlipped: Bool { true }
}

@MainActor
private final class ApprovalWindow: NSWindow, NSWindowDelegate, NSTextFieldDelegate, NSTextViewDelegate {
    private let modes: [ApprovalMode] = [.off, .suggest, .auto]
    private let sources = SessionSource.allCases
    private let popups = Dictionary(uniqueKeysWithValues: SessionSource.allCases.filter { $0 != .dsh }.map { ($0, NSPopUpButton()) })
    private let effectiveModes = Dictionary(uniqueKeysWithValues: SessionSource.allCases.map { ($0, NSTextField(wrappingLabelWithString: "")) })
    private let dshSuggest = NSButton(title: "开启评分建议", target: nil, action: nil)
    private let dshAuto = NSButton(title: "启用自动审批", target: nil, action: nil)
    private let dshOff = NSButton(title: "关闭并撤销", target: nil, action: nil)
    private let dshFields = Dictionary(uniqueKeysWithValues: DSHThresholdField.allCases.map { ($0, NSTextField()) })
    private let dshPolicy = NSTextField(wrappingLabelWithString: "")
    private let dshDestination = NSTextField(labelWithString: "")
    private let dshTip = NSTextField(wrappingLabelWithString: "")
    private let ruleSource = NSSegmentedControl(labels: SessionSource.allCases.map(\.displayName),
                                                trackingMode: .selectOne, target: nil, action: nil)
    private var selectedSource = SessionSource.dsh
    private var ruleDrafts: [SessionSource: String] = [:]
    private let rulesUndo = UndoManager()
    private let address = NSTextField()
    private let model = NSTextField()
    private let key = NSSecureTextField()
    private let forget = NSButton(checkboxWithTitle: "移除已保存的 Key", target: nil, action: nil)
    private let rulesScroll = NSTextView.scrollableTextView()
    private let logScroll = NSTextView.scrollableTextView()
    private var rules: NSTextView { rulesScroll.documentView as! NSTextView }
    private var log: NSTextView { logScroll.documentView as! NSTextView }
    private let test = NSButton(title: "测试模型连接", target: nil, action: nil)
    private let save = NSButton(title: "", target: nil, action: nil)
    private let status = NSTextField(wrappingLabelWithString: "")
    private var savedAddress = ""
    private var hasSavedKey = false
    private(set) var isOpen = false
    var onMode: ((SessionSource, ApprovalMode) -> Void)?
    var onSave: (() -> Void)?
    var onTest: (() -> Void)?
    var onConnectionEdit: (() -> Void)?
    var onClose: (() -> Void)?

    init() {
        let visible = NSScreen.main?.visibleFrame.size ?? NSSize(width: 690, height: 720)
        let width = min(650, visible.width - 24), height = min(680, visible.height - 48)
        super.init(contentRect: NSRect(x: 0, y: 0, width: width, height: height),
                   styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
        title = "AI 辅助审批"
        isReleasedWhenClosed = false
        contentMinSize = NSSize(width: min(500, width), height: min(300, height))
        delegate = self
        build()
        center()
    }

    func open() {
        isOpen = true
        if isMiniaturized { deminiaturize(nil) }
        NSApp.activate()
        makeKeyAndOrderFront(nil)
    }

    func windowWillClose(_ notification: Notification) {
        cancelConfirmation()
        makeFirstResponder(nil)
        key.stringValue = ""
        isOpen = false
        onClose?()
    }

    func load(_ preferences: ApprovalPreferences) {
        for source in sources { select(preferences[source].mode, for: source) }
        ruleDrafts = Dictionary(uniqueKeysWithValues: sources.map { ($0, preferences[$0].restrictions) })
        loadThresholds(preferences.dshThresholds)
        showRules(for: .dsh)
        loadModel(preferences.model)
        showStatus("")
    }

    func showSaved(_ preferences: ApprovalPreferences, for source: SessionSource) {
        select(preferences[source].mode, for: source)
        ruleDrafts[source] = preferences[source].restrictions
        if source == .dsh { loadThresholds(preferences.dshThresholds) }
        if selectedSource == source { showRules(for: source) }
        loadModel(preferences.model)
    }

    private func loadThresholds(_ thresholds: DSHThresholds) {
        for (field, input) in dshFields {
            let value = thresholds[keyPath: field.value]
            input.stringValue = (0...100).contains(value) ? String(value) : ""
        }
    }

    private func thresholdsDraft() -> DSHThresholds? {
        var thresholds = DSHThresholds()
        for (field, input) in dshFields {
            guard let value = DSHThresholdField.parse(input.stringValue.trimmingCharacters(in: .whitespaces)) else { return nil }
            thresholds[keyPath: field.value] = value
        }
        return thresholds
    }

    private func loadModel(_ preferences: ApprovalModelPreferences) {
        address.stringValue = preferences.address
        model.stringValue = preferences.name
        key.stringValue = ""
        savedAddress = preferences.address
        hasSavedKey = preferences.keyID != nil
        forget.state = .off
        refreshKeyUI()
    }

    func draft() -> ApprovalDraft {
        makeFirstResponder(nil)
        return ApprovalDraft(source: selectedSource, mode: selectedMode(for: selectedSource),
                             address: address.stringValue.trimmingCharacters(in: .whitespacesAndNewlines),
                             model: model.stringValue.trimmingCharacters(in: .whitespacesAndNewlines),
                             key: key.stringValue, forgetKey: forget.state == .on, restrictions: rules.string,
                             dshThresholds: selectedSource == .dsh ? thresholdsDraft() : nil)
    }

    func showRecords(_ entries: [String]) {
        log.string = entries.isEmpty ? "暂无审批记录。" : entries.joined(separator: "\n\n")
        log.scrollRangeToVisible(NSRange(location: 0, length: 0))
    }

    func showStatus(_ text: String, error: Bool = false) {
        status.stringValue = text
        status.textColor = error ? .systemRed : .secondaryLabelColor
    }

    func setTesting(_ testing: Bool) { test.isEnabled = !testing }

    func showEffectiveModes(_ preferences: ApprovalPreferences, connection: String, hasSuggestion: Bool) {
        for source in sources {
            let mode = source == .dsh ? preferences.dshMode : preferences[source].mode
            let text = "生效：\(mode.title)" + (source == .dsh ? " · " + connection : "")
            effectiveModes[source]?.stringValue = text
            effectiveModes[source]?.toolTip = text
        }
        let mode = preferences.dshMode
        dshSuggest.title = mode == .auto ? "降为建议" : "开启评分建议"
        dshSuggest.isEnabled = mode != .suggest
        dshAuto.isEnabled = mode == .suggest && hasSuggestion
        dshOff.isEnabled = mode != .off
        dshTip.stringValue = switch mode {
        case .off: "先保存共用模型，再开启评分建议并同意共享本轮请求摘要。"
        case .suggest where !hasSuggestion: "先让一个新请求得到评分，再启用代批。"
        case .suggest: "已收到评分。启用代批前，可在确认窗口查看最近一次建议。"
        case .auto: "每个符合条件的新请求仅批准一次。重启后仍会代批，直到你降为建议或关闭。"
        }
        let consent = mode == .off ? "未授权" : "已授权给下方服务"
        let thresholds = preferences.dshThresholds
        let saved = thresholds.valid ? "已保存阈值：\(thresholds.summary)" : "已保存阈值无效，请重新填写"
        dshPolicy.stringValue = "上下文共享：\(consent)\n\(saved)"
        let name = preferences.model.name.isEmpty ? "未设置" : preferences.model.name
        let address = preferences.model.address.isEmpty ? "未设置" : preferences.model.address
        let destination = "已保存模型：\(name) · API 基址：\(address)"
        dshDestination.stringValue = destination
        dshDestination.toolTip = destination
    }

    func confirmDSH(_ mode: ApprovalMode, destination: DSHContextConsent, thresholds: DSHThresholds, suggestion: String?,
                    _ apply: @escaping () -> Void) {
        let alert = NSAlert()
        alert.alertStyle = .warning
        let lifetime = "设置重启后仍生效。关闭后停止共享，已发送的内容和已提交的批准无法收回。"
        let thresholdText = "代批须同时达到：\(thresholds.summary)"
        if mode == .suggest {
            alert.messageText = "允许向此模型共享 DSH 请求上下文？"
            alert.informativeText = "只在主会话的工具请求等待审批时发送：本轮用户需求节选、操作和目标摘要、工作区短名、申请理由摘要、近期工具名和 DSH 补充规则。不发完整历史或文件正文。虽会过滤敏感信息，仍有泄露和费用风险。\n\n这次仅开启建议。更换服务或模型需重新授权。\(lifetime)\n\n\(thresholdText)"
            alert.accessoryView = confirmationDetails("共享目的地\n模型：\(destination.model)\nAPI 基址：\(destination.address)",
                                                      label: "DSH 上下文共享目的地", height: 62)
        } else if mode == .auto, let suggestion {
            alert.messageText = "允许 Pet 为 DSH 自动审批？"
            alert.informativeText = "只对后续符合规则、达到阈值且本机能核实为低风险的新请求逐次批准，不授予长期权限。模型可能误判。降为建议仍会发送摘要。\(lifetime)\n\n\(thresholdText)"
            alert.accessoryView = confirmationDetails("最近一次建议与分数\n\(suggestion)", label: "DSH 最近一次建议与分数", height: 96)
        } else {
            return
        }
        alert.addButton(withTitle: "取消")
        let confirm = alert.addButton(withTitle: mode == .suggest ? "同意共享并开启建议" : "确认自动审批")
        confirm.keyEquivalent = ""
        alert.beginSheetModal(for: self) { [weak self] response in
            if response == .alertSecondButtonReturn { apply() }
            else { self?.showStatus("已取消，DSH 设置未更改。") }
        }
    }

    private func confirmationDetails(_ value: String, label: String, height: CGFloat) -> NSScrollView {
        let details = NSTextView.scrollableTextView()
        details.frame = NSRect(x: 0, y: 0, width: 320, height: height)
        details.borderType = .bezelBorder
        details.hasVerticalScroller = true
        details.autohidesScrollers = true
        if let text = details.documentView as? NSTextView {
            text.isEditable = false
            text.isHorizontallyResizable = false
            text.textContainer?.widthTracksTextView = true
            text.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
            text.textContainerInset = NSSize(width: 4, height: 4)
            text.string = value
            text.setAccessibilityLabel(label)
        }
        return details
    }

    func confirmAutomatic(_ automatic: [SessionSource], source: SessionSource, previous: ApprovalMode,
                          _ apply: @escaping () -> Void) {
        let names = automatic.map(\.displayName).joined(separator: "、")
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "允许 \(names) 使用这份设置自动审批？"
        var details = ["仅对本地核验通过、模型也判断为低风险的只读请求，Pet 才会批准本次；不会授予持续权限。模型可能误判。"]
        if automatic.contains(.codex) { details.append("Codex：可能先于原生审核批准目录查询和项目文件读取。共用 Hooks 的客户端也会受影响。") }
        if automatic.contains(.antigravity) { details.append("Antigravity：目录查询和项目文件读取会在工具执行前核验，即使原本无需审批，也可能产生模型费用。") }
        details.append("失败、超时或不确定时交回原生流程，原生流程也可能不出现人工确认。")
        alert.informativeText = details.joined(separator: "\n\n")
        alert.addButton(withTitle: "取消")
        let confirm = alert.addButton(withTitle: "确认自动审批")
        confirm.keyEquivalent = ""
        alert.beginSheetModal(for: self) { [weak self] response in
            if response == .alertSecondButtonReturn { apply() }
            else if let self {
                if previous != .auto, selectedMode(for: source) == .auto { select(previous, for: source) }
                showStatus("已取消，未保存更改。")
            }
        }
    }

    func cancelConfirmation() {
        if let sheet = attachedSheet { endSheet(sheet, returnCode: .cancel) }
    }

    // An accessory app has no Edit menu to dispatch the standard editing shortcuts.
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if let responder = firstResponder as? NSTextView,
           event.modifierFlags.intersection([.command, .shift, .control, .option]) == .command {
            let letter = event.charactersIgnoringModifiers?.lowercased()
            if key.currentEditor() === responder, letter == "x" || letter == "c" { return true }
            let action: Selector?
            switch letter {
            case "x": action = #selector(NSText.cut(_:))
            case "c": action = #selector(NSText.copy(_:))
            case "v": action = #selector(NSText.paste(_:))
            case "a": action = #selector(NSText.selectAll(_:))
            default: action = nil
            }
            if let action, responder.tryToPerform(action, with: self) { return true }
        }
        return super.performKeyEquivalent(with: event)
    }

    func controlTextDidChange(_ notification: Notification) {
        if let input = notification.object as? NSTextField, dshFields.values.contains(where: { $0 === input }) {
            showStatus("DSH 阈值尚未保存。")
            return
        }
        onConnectionEdit?()
        showStatus("更改尚未保存。")
        if notification.object as? NSTextField === address {
            let cleared = !key.stringValue.isEmpty
            key.stringValue = ""
            refreshKeyUI()
            if cleared { showStatus("基址已编辑，已清空未保存的 API Key。") }
        }
    }

    func controlTextDidBeginEditing(_ notification: Notification) {
        if let input = notification.object as? NSTextField, dshFields.values.contains(where: { $0 === input }) {
            switchRules(to: .dsh, endEditing: false)
        }
    }

    func textDidChange(_ notification: Notification) {
        if notification.object as? NSTextView === rules { showStatus("\(selectedSource.displayName) 补充规则尚未保存。") }
    }

    func undoManager(for view: NSTextView) -> UndoManager? { view === rules ? rulesUndo : nil }

    private func selectedMode(for source: SessionSource) -> ApprovalMode {
        let index = popups[source]?.indexOfSelectedItem ?? -1
        return modes.indices.contains(index) ? modes[index] : .off
    }

    func select(_ mode: ApprovalMode, for source: SessionSource) {
        popups[source]?.selectItem(at: modes.firstIndex(of: mode) ?? 0)
    }

    private func showRules(for source: SessionSource) {
        selectedSource = source
        ruleSource.selectedSegment = sources.firstIndex(of: source) ?? 0
        rules.string = ruleDrafts[source, default: ""]
        rulesUndo.removeAllActions()
        rules.setSelectedRange(NSRange(location: 0, length: 0))
        rules.scrollRangeToVisible(NSRange(location: 0, length: 0))
        rules.setAccessibilityLabel("\(source.displayName) 补充规则与提示词")
        save.title = "保存 \(source.displayName) 及模型"
    }

    private func switchRules(to source: SessionSource, endEditing: Bool = true) {
        guard selectedSource != source else { return }
        if endEditing { makeFirstResponder(nil) }
        ruleDrafts[selectedSource] = rules.string
        showRules(for: source)
    }

    private func refreshKeyUI() {
        let current = try? ApprovalEndpoint(address.stringValue.trimmingCharacters(in: .whitespacesAndNewlines))
        let matches = hasSavedKey && current?.base.absoluteString == savedAddress
        forget.isEnabled = matches
        if !matches { forget.state = .off }
        key.isEnabled = forget.state != .on
        key.placeholderString = matches ? "已保存（留空保留）" : "输入新 Key；本机回环可留空"
    }

    @objc private func modePicked(_ popup: NSPopUpButton) {
        guard let source = sources.first(where: { popups[$0] === popup }) else { return }
        switchRules(to: source)
        onMode?(source, selectedMode(for: source))
    }
    @objc private func dshModePicked(_ button: NSButton) {
        switchRules(to: .dsh)
        onMode?(.dsh, button === dshOff ? .off : (button === dshAuto ? .auto : .suggest))
    }
    @objc private func ruleSourcePicked() {
        if sources.indices.contains(ruleSource.selectedSegment) { switchRules(to: sources[ruleSource.selectedSegment]) }
    }
    @objc private func savePressed() { onSave?() }
    @objc private func testPressed() { onTest?() }
    @objc private func forgetPicked() {
        onConnectionEdit?()
        showStatus("")
        key.stringValue = ""
        refreshKeyUI()
    }

    private func build() {
        for (source, popup) in popups {
            popup.addItems(withTitles: modes.map(\.title))
            popup.setAccessibilityLabel("\(source.displayName) 审批模式")
            popup.setContentCompressionResistancePriority(.required, for: .horizontal)
            popup.target = self
            popup.action = #selector(modePicked(_:))
        }
        ruleSource.target = self
        ruleSource.action = #selector(ruleSourcePicked)
        ruleSource.setAccessibilityLabel("补充规则来源")
        address.placeholderString = "https://api.example.com/v1"
        model.placeholderString = "模型名称"
        for field in [address, model, key] {
            field.delegate = self
            field.setContentHuggingPriority(.defaultLow, for: .horizontal)
        }
        forget.target = self
        forget.action = #selector(forgetPicked)
        save.target = self
        save.action = #selector(savePressed)
        test.target = self
        test.action = #selector(testPressed)
        rules.delegate = self
        rules.isRichText = false
        rules.allowsUndo = true
        rules.isAutomaticQuoteSubstitutionEnabled = false
        rules.isAutomaticDashSubstitutionEnabled = false
        log.isEditable = false
        log.isSelectable = true
        log.isHorizontallyResizable = false
        log.textContainer?.widthTracksTextView = true
        log.setAccessibilityLabel("审批记录")
        for scroll in [rulesScroll, logScroll] {
            scroll.borderType = .bezelBorder
            scroll.hasVerticalScroller = true
            scroll.autohidesScrollers = true
            let text = scroll.documentView as? NSTextView
            text?.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
            text?.textContainerInset = NSSize(width: 4, height: 4)
        }
        rulesScroll.heightAnchor.constraint(equalToConstant: 86).isActive = true
        logScroll.heightAnchor.constraint(equalToConstant: 174).isActive = true
        formatNote(status)
        status.heightAnchor.constraint(greaterThanOrEqualToConstant: 18).isActive = true

        let sections: [NSView] = [
            heading("DSH 评分"),
            dshSection(),
            heading("Codex 与 Antigravity"),
            note("只发送经本地核验的工具类别、文件类别、读取范围及补充规则，不发送原始指令、路径、对话或文件正文。"),
            sourceRow(.codex, warning: "可能影响原生自动审批：Pet 先于原生审核。"),
            sourceRow(.antigravity, warning: "可能影响原生自动审批：工具执行前会额外调用模型。"),
            note("仅建议不会代批；关闭或降为建议立即生效。请从各自的会话提醒菜单安装新版集成并确认信任。"),
            row("补充规则", ruleSource),
            note("规则只能收紧条件，请勿填写敏感信息。只保存所选来源的设置和共用模型。"),
            rulesScroll,
            heading("共用模型"),
            row("API 基址", address, fill: true),
            row("模型", model, fill: true),
            row("API Key", key, fill: true),
            row("", forget),
            note("测试只发送固定文本，不保存设置，也不提交审批。"),
            heading("审批记录 · 当前运行期间，最近 40 条"),
            logScroll,
        ]
        guard let contentView else { return }
        let page = NSScrollView()
        page.hasVerticalScroller = true
        page.autohidesScrollers = true
        page.translatesAutoresizingMaskIntoConstraints = false
        let document = ApprovalScrollContentView()
        page.documentView = document
        document.translatesAutoresizingMaskIntoConstraints = false
        let root = column(sections, spacing: 8)
        root.translatesAutoresizingMaskIntoConstraints = false
        document.addSubview(root)
        let buttons = NSStackView(views: [NSView(), test, save])
        let footer = column([status, buttons], spacing: 5)
        footer.translatesAutoresizingMaskIntoConstraints = false
        contentView.addSubview(page)
        contentView.addSubview(footer)
        NSLayoutConstraint.activate([
            page.leadingAnchor.constraint(equalTo: contentView.leadingAnchor),
            page.trailingAnchor.constraint(equalTo: contentView.trailingAnchor),
            page.topAnchor.constraint(equalTo: contentView.topAnchor),
            page.bottomAnchor.constraint(equalTo: footer.topAnchor, constant: -8),
            document.leadingAnchor.constraint(equalTo: page.contentView.leadingAnchor),
            document.topAnchor.constraint(equalTo: page.contentView.topAnchor),
            document.widthAnchor.constraint(equalTo: page.contentView.widthAnchor),
            root.leadingAnchor.constraint(equalTo: document.leadingAnchor, constant: 18),
            root.trailingAnchor.constraint(equalTo: document.trailingAnchor, constant: -18),
            root.topAnchor.constraint(equalTo: document.topAnchor, constant: 14),
            root.bottomAnchor.constraint(equalTo: document.bottomAnchor, constant: -12),
            footer.leadingAnchor.constraint(equalTo: contentView.leadingAnchor, constant: 18),
            footer.trailingAnchor.constraint(equalTo: contentView.trailingAnchor, constant: -18),
            footer.bottomAnchor.constraint(equalTo: contentView.bottomAnchor, constant: -12),
        ])
    }

    private func dshSection() -> NSStackView {
        let effective = effectiveModes[.dsh]!
        formatNote(effective)
        formatNote(dshPolicy)
        formatNote(dshDestination)
        dshDestination.lineBreakMode = .byTruncatingTail
        formatNote(dshTip)
        for button in [dshSuggest, dshAuto, dshOff] {
            button.target = self
            button.action = #selector(dshModePicked(_:))
        }
        let buttons = NSStackView(views: [dshSuggest, dshAuto, dshOff, NSView()])
        buttons.alignment = .centerY
        buttons.spacing = 6
        let groups = DSHThresholdField.allCases.map { field in
            let input = dshFields[field]!
            input.delegate = self
            input.alignment = .right
            input.placeholderString = "0–100"
            input.widthAnchor.constraint(equalToConstant: 61).isActive = true
            input.setAccessibilityLabel("DSH \(field.title)阈值（0 到 100）")
            let group = NSStackView(views: [NSTextField(labelWithString: field.title), input])
            group.alignment = .centerY
            group.spacing = 4
            return group
        }
        let thresholds = NSStackView(views: groups + [NSView()])
        thresholds.alignment = .centerY
        thresholds.spacing = 10
        return column([
            effective, dshPolicy, dshDestination, buttons, dshTip,
            thresholds,
            note("综合分：安全 35%、意图 30%、必要性 15%、影响范围 10%（越小越高）、可逆性 10%；置信度另计。四项阈值均为 0–100，代批须全部达标且通过本机核验。修改阈值、规则或密钥并保存，会停止处理当前请求，并从自动审批降为建议。"),
        ], spacing: 5)
    }

    private func column(_ views: [NSView], spacing: CGFloat) -> NSStackView {
        let column = NSStackView(views: views)
        column.orientation = .vertical
        column.alignment = .leading
        column.spacing = spacing
        for view in views { view.widthAnchor.constraint(equalTo: column.widthAnchor).isActive = true }
        return column
    }

    private func sourceRow(_ source: SessionSource, warning: String? = nil) -> NSStackView {
        let effective = effectiveModes[source]!
        formatNote(effective)
        let details = column([effective] + (warning.map { [note($0)] } ?? []), spacing: 2)
        let controls = NSStackView(views: [popups[source]!, details])
        controls.alignment = .centerY
        controls.spacing = 8
        return row(source.displayName, controls, fill: true)
    }

    private func heading(_ value: String) -> NSTextField {
        let title = NSTextField(labelWithString: value)
        title.font = .boldSystemFont(ofSize: NSFont.systemFontSize)
        return title
    }

    private func note(_ value: String) -> NSTextField {
        let label = NSTextField(wrappingLabelWithString: value)
        formatNote(label)
        return label
    }

    private func formatNote(_ label: NSTextField) {
        label.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        label.textColor = .secondaryLabelColor
        label.lineBreakMode = .byCharWrapping
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        label.setContentCompressionResistancePriority(.required, for: .vertical)
    }

    private func row(_ name: String, _ control: NSView, fill: Bool = false) -> NSStackView {
        let label = NSTextField(labelWithString: name)
        label.widthAnchor.constraint(equalToConstant: 92).isActive = true
        if fill { control.setAccessibilityLabel(name) }
        let row = NSStackView(views: fill ? [label, control] : [label, control, NSView()])
        row.alignment = .centerY
        row.spacing = 8
        return row
    }

}
