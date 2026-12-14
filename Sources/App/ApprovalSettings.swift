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
        panel?.showEffectiveModes(preferences, connection: connection.rawValue)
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
        preferences[source].mode
    }

    func integrationRemoved(_ source: SessionSource) {
        // A running client can keep invoking cached handlers until it reloads.
        // Removing its integration also revokes any pending confirmation sheet.
        panel?.cancelConfirmation()
        panel?.select(.off, for: source)
        selectMode(.off, for: source)
    }

    func record(_ text: String) {
        let clean = text.unicodeScalars.prefix(180).map { scalar in
            CharacterSet.controlCharacters.contains(scalar) || CharacterSet.newlines.contains(scalar)
                ? " " : String(scalar)
        }.joined()
        let time = Date.now.formatted(.dateTime.month().day().hour().minute().second())
        entries.insert(time + "  " + clean, at: 0)
        if entries.count > 40 { entries.removeLast() }
        if let panel, panel.isOpen { panel.showRecords(entries) }
    }

    func review(summary: String, for source: SessionSource = .dsh) async throws -> ApprovalVerdict {
        let saved = preferences, version = generations[source, default: 0]
        guard saved[source].mode != .off else { throw ApprovalModelError.disabled }
        let endpoint = try ApprovalEndpoint(saved.model.address)
        var key: String?
        if let id = saved.model.keyID { key = try await ApprovalCredentialStore.read(id, endpoint: endpoint, interactive: false) }
        try Task.checkCancellation()
        guard generations[source, default: 0] == version else { throw ApprovalModelError.disabled }
        let result = try await ApprovalModel.review(endpoint: endpoint, model: saved.model.name, key: key,
                                                    restrictions: saved[source].restrictions, summary: summary, for: source)
        try Task.checkCancellation()
        guard generations[source, default: 0] == version else { throw ApprovalModelError.disabled }
        return result
    }

    private func publish(_ next: ApprovalPreferences) {
        let sources = SessionSource.allCases
        let changed = Set(next.model == preferences.model ? sources.filter { next[$0] != preferences[$0] } : sources)
        guard !changed.isEmpty else { return }
        preferences = next
        defaults.set(next.dictionary, forKey: Self.defaultsKey)
        for source in changed { generations[source, default: 0] &+= 1 }
        refreshStatus()
        onChange?(changed)
    }

    private func selectMode(_ mode: ApprovalMode, for source: SessionSource) {
        cancelTest()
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
            next[draft.source] = ApprovalSourcePreferences(mode: draft.mode, restrictions: draft.restrictions)
            next.model = ApprovalModelPreferences(address: endpoint?.base.absoluteString ?? "", name: draft.model,
                                                  keyID: reusableKeyID(draft, endpoint: endpoint))
            let sources = SessionSource.allCases
            let active = sources.contains { next[$0].mode != .off }
            if active, endpoint == nil { throw ApprovalModelError.address }
            if active || !draft.model.isEmpty { try ApprovalModel.validateModel(draft.model) }
            if active, endpoint?.isLoopback == false, next.model.keyID == nil, draft.key.isEmpty {
                throw ApprovalModelError.keyRequired
            }
            let modelChanged = next.model != preferences.model || !draft.key.isEmpty
            let automatic = sources.filter { next[$0].mode == .auto && (modelChanged || next[$0] != preferences[$0]) }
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
            publish(next)
            panel?.showSaved(next, for: draft.source)
            panel?.showStatus("已保存 \(draft.source.displayName) 设置和共用模型。")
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
        panel?.showStatus((error as? ApprovalModelError)?.errorDescription ?? "操作失败，请重试。", error: true)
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
}

private struct ApprovalPreferences {
    var model: ApprovalModelPreferences
    private var sources: [SessionSource: ApprovalSourcePreferences] = [:]

    subscript(source: SessionSource) -> ApprovalSourcePreferences {
        get { sources[source, default: ApprovalSourcePreferences()] }
        set { sources[source] = newValue }
    }

    init(_ dictionary: [String: Any]?) {
        model = ApprovalModelPreferences(address: dictionary?["address"] as? String ?? "",
                                         name: dictionary?["model"] as? String ?? "",
                                         keyID: (dictionary?["keyID"] as? String).flatMap(UUID.init(uuidString:)))
        for source in SessionSource.allCases {
            let mode = (dictionary?[source.rawValue + "Mode"] as? String).flatMap(ApprovalMode.init(rawValue:)) ?? .off
            let restrictions = dictionary?[source.rawValue + "Restrictions"] as? String ?? ""
            self[source] = ApprovalSourcePreferences(mode: mode, restrictions: restrictions)
        }
    }

    var dictionary: [String: String] {
        var storage = ["address": model.address, "model": model.name]
        storage["keyID"] = model.keyID?.uuidString
        for source in SessionSource.allCases {
            storage[source.rawValue + "Mode"] = self[source].mode.rawValue
            storage[source.rawValue + "Restrictions"] = self[source].restrictions
        }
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
}

@MainActor
private final class ApprovalWindow: NSWindow, NSWindowDelegate, NSTextFieldDelegate, NSTextViewDelegate {
    private let modes: [ApprovalMode] = [.off, .suggest, .auto]
    private let sources = SessionSource.allCases
    private let popups = Dictionary(uniqueKeysWithValues: SessionSource.allCases.map { ($0, NSPopUpButton()) })
    private let effectiveModes = Dictionary(uniqueKeysWithValues: SessionSource.allCases.map { ($0, NSTextField(wrappingLabelWithString: "")) })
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
        super.init(contentRect: NSRect(x: 0, y: 0, width: 650, height: 714),
                   styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
        title = "AI 辅助审批"
        isReleasedWhenClosed = false
        contentMinSize = NSSize(width: 560, height: 680)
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
        makeFirstResponder(nil)
        key.stringValue = ""
        isOpen = false
        onClose?()
    }

    func load(_ preferences: ApprovalPreferences) {
        for source in sources { select(preferences[source].mode, for: source) }
        ruleDrafts = Dictionary(uniqueKeysWithValues: sources.map { ($0, preferences[$0].restrictions) })
        showRules(for: .dsh)
        loadModel(preferences.model)
        showStatus("")
    }

    func showSaved(_ preferences: ApprovalPreferences, for source: SessionSource) {
        select(preferences[source].mode, for: source)
        ruleDrafts[source] = preferences[source].restrictions
        if selectedSource == source { showRules(for: source) }
        loadModel(preferences.model)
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
                             key: key.stringValue, forgetKey: forget.state == .on, restrictions: rules.string)
    }

    func showRecords(_ entries: [String]) {
        log.string = entries.isEmpty ? "暂无审批记录。" : entries.joined(separator: "\n")
        log.scrollRangeToVisible(NSRange(location: 0, length: 0))
    }

    func showStatus(_ text: String, error: Bool = false) {
        status.stringValue = text
        status.textColor = error ? .systemRed : .secondaryLabelColor
    }

    func setTesting(_ testing: Bool) { test.isEnabled = !testing }

    func showEffectiveModes(_ preferences: ApprovalPreferences, connection: String) {
        for source in sources {
            let text = "生效：\(preferences[source].mode.title)" + (source == .dsh ? " · " + connection : "")
            effectiveModes[source]?.stringValue = text
            effectiveModes[source]?.toolTip = text
        }
    }

    func confirmAutomatic(_ automatic: [SessionSource], source: SessionSource, previous: ApprovalMode,
                          _ apply: @escaping () -> Void) {
        let names = automatic.map(\.displayName).joined(separator: "、")
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "允许 \(names) 使用这份设置自动审批？"
        var details = ["仅对本地核验通过、模型也判断为低风险的只读请求，Pet 才会批准本次；不会授予持续权限。模型可能误判。"]
        if automatic.contains(.dsh) {
            details.append("DSH 仅在已等待人工审批时介入，限核验过的项目源码和文档读取、无参数 job_list 或 list_agents。失败或不确定时仍由你决定。")
        }
        if automatic.contains(.codex) { details.append("Codex：可能先于原生审核批准目录查询和项目文件读取。共用 Hooks 的客户端也会受影响。") }
        if automatic.contains(.antigravity) { details.append("Antigravity：目录查询和项目文件读取会在工具执行前核验，即使原本无需审批，也可能产生模型费用。") }
        if automatic.contains(where: { $0 != .dsh }) {
            details.append("失败、超时或不确定时交回原生流程，原生流程也可能不出现人工确认。")
        }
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
        onConnectionEdit?()
        showStatus("更改尚未保存。")
        if notification.object as? NSTextField === address {
            let cleared = !key.stringValue.isEmpty
            key.stringValue = ""
            refreshKeyUI()
            if cleared { showStatus("基址已编辑，已清空未保存的 API Key。") }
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

    private func switchRules(to source: SessionSource) {
        guard selectedSource != source else { return }
        makeFirstResponder(nil)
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
        log.setAccessibilityLabel("审批记录")
        for scroll in [rulesScroll, logScroll] {
            scroll.borderType = .bezelBorder
            scroll.hasVerticalScroller = true
            scroll.autohidesScrollers = true
            let text = scroll.documentView as? NSTextView
            text?.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
            text?.textContainerInset = NSSize(width: 4, height: 4)
        }
        rulesScroll.heightAnchor.constraint(greaterThanOrEqualToConstant: 64).isActive = true
        logScroll.heightAnchor.constraint(greaterThanOrEqualToConstant: 64).isActive = true
        rulesScroll.setContentHuggingPriority(.defaultLow, for: .vertical)
        logScroll.setContentHuggingPriority(.defaultLow, for: .vertical)
        status.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        status.heightAnchor.constraint(greaterThanOrEqualToConstant: 32).isActive = true

        let sections: [NSView] = [
            note("模型只收到经本地核验的工具类别、文件类别、读取范围及补充规则。DSH 另含原生审核转交状态。不发原始指令、路径、对话或文件正文。测试只发送固定文本。"),
            sourceRow(.dsh),
            sourceRow(.codex, warning: "可能影响原生自动审批：Pet 先于原生审核。"),
            sourceRow(.antigravity, warning: "可能影响原生自动审批：工具执行前会额外调用模型。"),
            note("仅建议不会代你批准。关闭或降为建议立即生效，其他更改需保存。Codex 和 Antigravity 需要新版集成；请从各自的会话提醒菜单安装并确认信任。"),
            row("补充规则", ruleSource),
            note("规则仅收紧本地允许范围，请勿填写敏感信息。保存仅写入所选来源与共用模型。"),
            rulesScroll,
            heading("共用模型"),
            row("API 基址", address, fill: true),
            row("模型", model, fill: true),
            row("API Key", key, fill: true),
            row("", forget),
            heading("审批记录 · 当前运行期间，最近 40 条"),
            logScroll,
            status,
            NSStackView(views: [NSView(), test, save]),
        ]
        let root = NSStackView(views: sections)
        root.orientation = .vertical
        root.alignment = .leading
        root.spacing = 6
        root.translatesAutoresizingMaskIntoConstraints = false
        guard let contentView else { return }
        contentView.addSubview(root)
        let balance = rulesScroll.heightAnchor.constraint(equalTo: logScroll.heightAnchor)
        balance.priority = .defaultHigh
        balance.isActive = true
        for view in sections { view.widthAnchor.constraint(equalTo: root.widthAnchor).isActive = true }
        NSLayoutConstraint.activate([
            root.leadingAnchor.constraint(equalTo: contentView.leadingAnchor, constant: 20),
            root.trailingAnchor.constraint(equalTo: contentView.trailingAnchor, constant: -20),
            root.topAnchor.constraint(equalTo: contentView.topAnchor, constant: 16),
            root.bottomAnchor.constraint(equalTo: contentView.bottomAnchor, constant: -16),
        ])
        initialFirstResponder = popups[.dsh]
    }

    private func sourceRow(_ source: SessionSource, warning: String? = nil) -> NSStackView {
        let effective = effectiveModes[source]!
        formatNote(effective)
        let details = NSStackView(views: [effective] + (warning.map { [note($0)] } ?? []))
        details.orientation = .vertical
        details.alignment = .leading
        details.spacing = 2
        for view in details.arrangedSubviews { view.widthAnchor.constraint(equalTo: details.widthAnchor).isActive = true }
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
