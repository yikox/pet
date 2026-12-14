import AppKit

// Never make these panels key: their controls handle the first click without taking input focus.
private final class PetPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    init(content: NSView, shadow: Bool) {
        super.init(contentRect: content.frame, styleMask: [.borderless, .nonactivatingPanel],
                   backing: .buffered, defer: false)
        isOpaque = false
        backgroundColor = .clear
        hasShadow = shadow
        hidesOnDeactivate = false
        becomesKeyOnlyIfNeeded = true
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        isReleasedWhenClosed = false
        contentView = content
    }
}

private final class PetDragView: NSView {
    var move: ((NSPoint, NSPoint) -> Void)?
    var finish: (() -> Void)?
    var click: (() -> Void)?
    private let threshold: CGFloat = 4
    private var grab: (point: NSPoint, origin: NSPoint)?
    private var moved = false

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: .openHand)
    }

    override func mouseDown(with event: NSEvent) {
        guard let window else { return }
        moved = false
        grab = (window.convertPoint(toScreen: event.locationInWindow), window.frame.origin)
    }

    override func mouseDragged(with event: NSEvent) {
        guard let grab else { return }
        let point = NSEvent.mouseLocation
        let dx = point.x - grab.point.x, dy = point.y - grab.point.y
        guard moved || hypot(dx, dy) >= threshold else { return }
        moved = true
        move?(NSPoint(x: grab.origin.x + dx, y: grab.origin.y + dy), point)
    }

    override func mouseUp(with event: NSEvent) {
        guard let grab else { return }
        self.grab = nil
        if moved { finish?(); return }
        guard let point = window?.convertPoint(toScreen: event.locationInWindow),
              hypot(point.x - grab.point.x, point.y - grab.point.y) < threshold else { return }
        click?()
    }

    override func accessibilityPerformPress() -> Bool {
        click?()
        return true
    }
}

@MainActor
final class PetDesktop: NSObject, NSWindowDelegate {
    private static let scales = [75, 100, 125, 150]
    private static let cardSizeKey = "Pet.cardSize"
    // Keep existing reminder preferences when sharing the position with the list.
    private static let cardPositionKey = "Pet.bubblePosition"
    private static let cardOffsetKey = "Pet.bubbleOffset"
    private static let antigravityID = "com.google.antigravity"
    private static let displayNumber = NSDeviceDescriptionKey("NSScreenNumber")
    private let defaults = UserDefaults.standard
    private let center: MessageCenter
    private let sessions: SessionCenter
    private let avatar = PetAvatarView(frame: NSRect(x: 0, y: 0, width: 160, height: 160))
    private let bubble = PetBubbleView()
    private let list = SessionListView()
    private let badge = SessionBadgeView()
    private let dragView = PetDragView()
    private let status = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
    private let toggleItem = NSMenuItem()
    private let floatItem = NSMenuItem()
    private var scaleItems: [NSMenuItem] = []
    private let cardSizeMenu = NSMenu()
    private let cardPositionMenu = NSMenu()
    private let petPanel: PetPanel
    private let cardPanel: PetPanel
    private var screen: NSScreen?
    private var placement = CardPlacement()
    private var cardPosition = CardPosition.automatic
    private var cardOffset: NSPoint?
    private var currentCard: DraggableCardView { showingSessions ? list : bubble }
    private var scale = 100
    private var floating = true
    private var shown = true
    private var rendering = false
    private var showingSessions = false
    private var cardShown = false
    private var cardReady = false
    private var transition = 0
    private var messages: [PetMessage] = []
    private var selectedID: String?
    private var reportedID: String?

    init(center: MessageCenter, sessions: SessionCenter) {
        self.center = center
        self.sessions = sessions
        let container = NSView(frame: avatar.frame)
        avatar.autoresizingMask = [.width, .height]
        dragView.frame = container.bounds
        dragView.autoresizingMask = [.width, .height]
        dragView.setAccessibilityElement(true)
        dragView.setAccessibilityRole(.button)
        dragView.setAccessibilityLabel("切换 Agent 会话列表")
        container.addSubview(avatar)
        container.addSubview(badge)
        container.addSubview(dragView)
        petPanel = PetPanel(content: container, shadow: false)
        cardPanel = PetPanel(content: bubble, shadow: true)
        super.init()

        let savedScale = defaults.integer(forKey: "Pet.scale")
        if Self.scales.contains(savedScale) { scale = savedScale }
        let savedCardSize = defaults.string(forKey: Self.cardSizeKey).flatMap(CardSize.init(rawValue:))
        applyCardSize(savedCardSize ?? .compact)
        if let offset = defaults.array(forKey: Self.cardOffsetKey) as? [Double],
           offset.count == 2, offset.allSatisfy(\.isFinite) {
            cardOffset = NSPoint(x: offset[0], y: offset[1])
        }
        if let mode = defaults.string(forKey: Self.cardPositionKey).flatMap(CardPosition.init(rawValue:)),
           mode != .custom || cardOffset != nil { cardPosition = mode }
        floating = defaults.object(forKey: "Pet.floating") as? Bool ?? true
        petPanel.delegate = self
        cardPanel.delegate = self
        cardPanel.ignoresMouseEvents = true
        dragView.move = { [weak self] origin, pointer in self?.drag(to: origin, pointer: pointer) }
        dragView.finish = { [weak self] in self?.storePosition() }
        dragView.click = { [weak self] in
            guard let self else { return }
            setSessionsShown(!showingSessions)
        }
        bubble.navigate = { [weak self] step in self?.navigate(by: step) }
        bubble.dismiss = { [weak self] in
            guard let self, let selectedID else { return }
            center.dismiss(id: selectedID)
        }
        bubble.resized = { [weak self] in self?.positionCard() }
        bubble.move = { [weak self] point, finished in self?.moveCard(to: point, finished: finished) }
        list.move = bubble.move
        bubble.open = { [weak sessions] row in sessions?.open(row) }
        list.open = bubble.open
        list.dismiss = { [weak self] in self?.setSessionsShown(false) }
        sessions.openCodex = { Self.openDesktopApp("com.openai.codex", link: $0, completion: $1) }
        sessions.openAntigravity = { Self.openDesktopApp(Self.antigravityID, completion: $0) }
        NSWorkspace.shared.notificationCenter.addObserver(
            self, selector: #selector(appExited(_:)), name: NSWorkspace.didTerminateApplicationNotification, object: nil
        )
        sessions.onOpened = { [weak self] source in
            switch source {
            case .dsh: self?.raiseHarness()
            case .codex, .antigravity: self?.setSessionsShown(false)
            }
        }
        sessions.onOpenFailed = { [weak self] source in self?.navigationFailed(for: source) }
        sessions.onChange = { [weak self] in self?.sessionsChanged() }
        center.onChange = { [weak self] in self?.messagesChanged() }

        installMenu()
        applyLevels()
        restorePosition()
        sessionsChanged()
        messagesChanged()
    }

    private func installMenu() {
        if let button = status.button {
            button.image = WhaleMenuIcon.makeImage(accessibilityDescription: "Pet 桌宠")
            button.toolTip = "Pet 桌宠"
        }
        let menu = NSMenu()
        menu.autoenablesItems = false
        func add(_ title: String, _ action: Selector, key: String = "") -> NSMenuItem {
            let item = menu.addItem(withTitle: title, action: action, keyEquivalent: key)
            item.target = self
            return item
        }
        toggleItem.target = self
        toggleItem.action = #selector(toggleShown)
        menu.addItem(toggleItem)
        floatItem.title = "保持置顶"
        floatItem.target = self
        floatItem.action = #selector(toggleFloating)
        menu.addItem(floatItem)

        let zoom = NSMenuItem(title: "桌宠缩放", action: nil, keyEquivalent: "")
        let zoomMenu = NSMenu()
        zoomMenu.autoenablesItems = false
        for value in Self.scales {
            let item = zoomMenu.addItem(withTitle: "\(value)%", action: #selector(changeScale(_:)), keyEquivalent: "")
            item.target = self
            item.tag = value
            scaleItems.append(item)
        }
        zoom.submenu = zoomMenu
        menu.addItem(zoom)

        let sizing = NSMenuItem(title: "消息框大小", action: nil, keyEquivalent: "")
        cardSizeMenu.autoenablesItems = false
        for size in CardSize.allCases {
            let item = cardSizeMenu.addItem(withTitle: size.title, action: #selector(changeCardSize(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = size.rawValue
        }
        sizing.submenu = cardSizeMenu
        menu.addItem(sizing)

        let location = NSMenuItem(title: "消息框位置", action: nil, keyEquivalent: "")
        cardPositionMenu.autoenablesItems = false
        for position in CardPosition.allCases {
            let item = cardPositionMenu.addItem(withTitle: position.title, action: #selector(changeCardPosition(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = position.rawValue
        }
        location.submenu = cardPositionMenu
        menu.addItem(location)
        menu.addItem(.separator())
        _ = add("选择 Live2D 模型…", #selector(chooseModel))
        _ = add("使用内置形象", #selector(useDefaultAvatar))
        menu.addItem(.separator())
        _ = add("AI 辅助审批…", #selector(manageApprovals))
        _ = add("Codex 会话提醒…", #selector(manageCodex))
        _ = add("Antigravity 会话提醒…", #selector(manageAntigravity))
        _ = add("预览等待提醒", #selector(showExample))
        _ = add("退出 Pet", #selector(quit), key: "q")
        status.menu = menu
        updateMenu()
    }

    private func updateMenu() {
        toggleItem.title = shown ? "隐藏桌宠" : "显示桌宠"
        floatItem.state = floating ? .on : .off
        scaleItems.forEach { $0.state = $0.tag == scale ? .on : .off }
        cardSizeMenu.items.forEach { $0.state = ($0.representedObject as? String) == bubble.cardSize.rawValue ? .on : .off }
        for item in cardPositionMenu.items {
            let mode = item.representedObject as? String
            item.state = mode == cardPosition.rawValue ? .on : .off
            if mode == CardPosition.custom.rawValue {
                item.isEnabled = cardOffset != nil
                item.title = cardOffset == nil ? "自定义（拖动后）" : "自定义"
            }
        }
    }

    @objc private func toggleShown() { setShown(!shown) }

    private func setShown(_ value: Bool) {
        guard shown != value else { return }
        shown = value
        if !shown { showingSessions = false }
        updateMenu()
        refreshWindows()
    }

    @objc private func toggleFloating() {
        floating.toggle()
        defaults.set(floating, forKey: "Pet.floating")
        applyLevels()
        updateMenu()
    }

    private func applyLevels() {
        let level: NSWindow.Level = floating ? .floating : .normal
        petPanel.level = level
        cardPanel.level = level
    }

    @objc private func changeScale(_ item: NSMenuItem) {
        scale = item.tag
        defaults.set(scale, forKey: "Pet.scale")
        restorePosition()
        updateMenu()
    }

    @objc private func changeCardSize(_ item: NSMenuItem) {
        guard let raw = item.representedObject as? String, let size = CardSize(rawValue: raw) else { return }
        applyCardSize(size)
        defaults.set(size.rawValue, forKey: Self.cardSizeKey)
        updateMenu()
        if cardShown {
            positionCard()
            cardPanel.contentView?.layoutSubtreeIfNeeded()
        }
    }

    private func applyCardSize(_ size: CardSize) {
        bubble.cardSize = size
        list.cardSize = size
    }

    @objc private func changeCardPosition(_ item: NSMenuItem) {
        guard let raw = item.representedObject as? String, let mode = CardPosition(rawValue: raw),
              mode != .custom || cardOffset != nil else { return }
        currentCard.cancelMove()
        setCardPosition(mode)
        positionCard()
        reportVisibleMessage()
    }

    private func setCardPosition(_ mode: CardPosition) {
        cardPosition = mode
        defaults.set(mode.rawValue, forKey: Self.cardPositionKey)
        updateMenu()
    }

    private func moveCard(to point: NSPoint, finished: Bool) {
        guard cardShown else { return }
        // Pause the visible lifetime of short-lived notifications during a drag.
        reportVisibleMessage()
        guard let frame = positionCard(dragCenter: point) else { return }
        guard finished else { return }
        // Save the visible card center, not the panel origin: its tail can flip sides.
        let offset = NSPoint(x: frame.midX - petPanel.frame.midX, y: frame.midY - petPanel.frame.midY)
        cardOffset = offset
        defaults.set([Double(offset.x), Double(offset.y)], forKey: Self.cardOffsetKey)
        setCardPosition(.custom)
    }

    @objc private func chooseModel() {
        setShown(true)
        avatar.chooseModel()
    }
    @objc private func useDefaultAvatar() { avatar.useDefaultAvatar() }
    @objc private func manageApprovals() { sessions.approvalSettings.show() }
    @objc private func manageCodex() {
        if CodexHookSettings.manage() {
            sessions.codex.clear()
            sessions.approvalSettings.integrationRemoved(.codex)
        }
    }
    @objc private func manageAntigravity() {
        if AntigravityPluginSettings.manage() {
            sessions.antigravity.clear()
            sessions.approvalSettings.integrationRemoved(.antigravity)
        }
    }
    @objc private func showExample() {
        setShown(true)
        center.upsert(id: "local.pet.example", kind: .waiting, source: "Pet · 示例提醒",
                      text: "方案已准备好，正在等你确认。请回到原会话处理，点「知道了」只会关闭提醒。")
    }
    @objc private func quit() { NSApp.terminate(nil) }

    private func displayID(_ screen: NSScreen) -> String? {
        guard let number = screen.deviceDescription[Self.displayNumber] as? NSNumber else { return nil }
        guard let uuid = CGDisplayCreateUUIDFromDisplayID(number.uint32Value)?.takeRetainedValue() else {
            return number.stringValue
        }
        return CFUUIDCreateString(nil, uuid) as String
    }

    private func visibleBounds(_ screen: NSScreen) -> NSRect {
        let frame = screen.visibleFrame
        return frame.insetBy(dx: min(12, frame.width / 8), dy: min(12, frame.height / 8))
    }

    private func petSize(in bounds: NSRect) -> CGFloat {
        min(160 * CGFloat(scale) / 100, bounds.width, bounds.height)
    }

    func restorePosition() {
        let saved = defaults.dictionary(forKey: "Pet.position")
        let screenID = saved?["display"] as? String
        let matching = screenID.flatMap { id in NSScreen.screens.first { displayID($0) == id } }
        screen = matching ?? NSScreen.main ?? NSScreen.screens.first
        if let screen {
            let bounds = visibleBounds(screen)
            let size = petSize(in: bounds)
            let x = matching == nil ? 1 : CGFloat(min(1, max(0, saved?["x"] as? Double ?? 1)))
            let y = matching == nil ? 0 : CGFloat(min(1, max(0, saved?["y"] as? Double ?? 0)))
            placePet(at: NSPoint(x: bounds.minX + (bounds.width - size) * x,
                                 y: bounds.minY + (bounds.height - size) * y), in: bounds)
        }
        refreshWindows()
    }

    private func storePosition() {
        guard let screen, let id = displayID(screen) else { return }
        let bounds = visibleBounds(screen)
        let frame = petPanel.frame
        let x = (frame.minX - bounds.minX) / max(1, bounds.width - frame.width)
        let y = (frame.minY - bounds.minY) / max(1, bounds.height - frame.height)
        defaults.set(["display": id, "x": Double(x), "y": Double(y)], forKey: "Pet.position")
    }

    private func drag(to origin: NSPoint, pointer: NSPoint) {
        let screens = NSScreen.screens
        guard let target = screens.first(where: { $0.frame.contains(pointer) }) ?? screen else { return }
        screen = target
        placePet(at: origin, in: visibleBounds(target))
        positionCard()
    }

    private func placePet(at origin: NSPoint, in bounds: NSRect) {
        let size = petSize(in: bounds)
        badge.setFrameOrigin(NSPoint(x: min(size - badge.frame.width, floor(size * 0.62)), y: 0))
        petPanel.setFrame(NSRect(x: min(max(origin.x, bounds.minX), bounds.maxX - size),
                                 y: min(max(origin.y, bounds.minY), bounds.maxY - size),
                                 width: size, height: size), display: true)
    }

    @discardableResult
    private func positionCard(dragCenter: NSPoint? = nil) -> NSRect? {
        guard let screen, shown, showingSessions || selectedID != nil else { return nil }
        let bounds = visibleBounds(screen)
        let pet = petPanel.frame
        // Incoming messages can relayout either card while the title is being dragged.
        let dragging = dragCenter ?? currentCard.dragCenter
        let target = dragging ?? cardOffset.map { NSPoint(x: pet.midX + $0.x, y: pet.midY + $0.y) }
        let frame = placement.frame(near: pet, in: bounds, size: bubble.cardSize,
                                    position: dragging == nil ? cardPosition : .custom, target: target,
                                    measure: showingSessions ? list.size(fitting:) : bubble.size(fitting:))
        let panelFrame = showingSessions ? frame : bubble.panelFrame(for: frame, pointingAt: pet)
        if cardPanel.frame != panelFrame { cardPanel.setFrame(panelFrame, display: true) }
        return frame
    }

    private func setSessionsShown(_ value: Bool) {
        guard showingSessions != value else { return }
        showingSessions = value
        if value {
            reportVisibleMessage()
            list.update(sessions.sessions, resetScroll: true)
        }
        refreshWindows()
    }

    // The desktop URL only raises DSH. The plugin must select the requested ID
    // and acknowledge our click first; a passive update can never take focus.
    private func raiseHarness() {
        guard let app = NSRunningApplication.runningApplications(withBundleIdentifier: "com.deepseek.dsh").first,
              let url = app.bundleURL, let link = URL(string: "dsh://open") else {
            navigationFailed(for: .dsh)
            return
        }
        setSessionsShown(false)
        NSWorkspace.shared.open([link], withApplicationAt: url, configuration: .init()) { [weak self] _, error in
            if error != nil { Task { @MainActor in self?.navigationFailed(for: .dsh) } }
        }
    }

    @objc private func appExited(_ notification: Notification) {
        guard let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
              app.bundleIdentifier == Self.antigravityID else { return }
        sessions.antigravity.clear()
    }

    private static func openDesktopApp(_ bundleID: String, link: URL? = nil, completion: @escaping (Bool) -> Void) {
        // Resolve the installed bundle, not the default handler or only running clients.
        let workspace = NSWorkspace.shared
        guard let bundleURL = workspace.urlForApplication(withBundleIdentifier: bundleID),
              bundleURL.isFileURL, Bundle(url: bundleURL)?.bundleIdentifier == bundleID else {
            completion(false)
            return
        }
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = true
        configuration.promptsUserIfNeeded = false
        let finish: @Sendable (NSRunningApplication?, Error?) -> Void = { application, error in
            let opened = error == nil && application?.bundleIdentifier == bundleID
            Task { @MainActor in completion(opened) }
        }
        if let link {
            workspace.open([link], withApplicationAt: bundleURL, configuration: configuration, completionHandler: finish)
        } else {
            workspace.openApplication(at: bundleURL, configuration: configuration, completionHandler: finish)
        }
    }

    private func navigationFailed(for source: SessionSource) {
        let id = "pet.\(source.rawValue).navigation"
        let text = switch source {
        case .dsh: "未能打开 DSH 会话。请确认 DSH 已连接，再点桌宠重试。"
        case .codex: "未能打开 Codex 会话。请确认已安装 Codex 桌面应用，再点桌宠重试。"
        case .antigravity: "未能打开 Antigravity 桌面应用。请确认已安装 Antigravity，再点桌宠重试。"
        }
        center.upsert(id: id, kind: .info, source: source.displayName, text: text)
        selectedID = id
        if showingSessions { setSessionsShown(false) } else { refreshWindows() }
    }

    private func sessionsChanged() {
        let rows = sessions.sessions
        sessions.approvalSettings.connection = sessions.approvalConnected ? .ready : (sessions.connected ? .reminders : .offline)
        badge.update(rows)
        let counts = SessionPhase.allCases.compactMap { phase -> String? in
            let n = rows.count { $0.phase == phase }
            return n == 0 ? nil : "\(n) 个\(phase.badge.title)"
        }
        var summary = rows.isEmpty ? "暂无会话" : counts.joined(separator: " · ")
        if !sessions.connected { summary += "\nDSH 未连接" }
        dragView.toolTip = "单击查看 Agent 会话，拖动调整位置\n\(summary)"
        dragView.setAccessibilityHelp(dragView.toolTip)
        bubble.openingKeys = sessions.openingKeys
        list.openingKeys = sessions.openingKeys
        guard showingSessions else { return }
        list.update(rows)
        positionCard()
    }

    private func messagesChanged() {
        let next = center.messages
        // Only a promotion or a new urgent message may interrupt manual paging.
        // A question must not replace a visible approval, even during a snapshot refresh.
        let previous = Dictionary(uniqueKeysWithValues: messages.map { ($0.id, priority($0)) })
        let promoted = next.first { priority($0) > previous[$0.id, default: 0] }
        if let selected = next.first(where: { $0.id == selectedID }) {
            let rank = priority(selected)
            if previous[selected.id, default: 0] > rank, let first = next.first, priority(first) > rank {
                selectedID = first.id
            } else if let promoted, priority(promoted) >= rank {
                selectedID = promoted.id
            }
        } else {
            selectedID = next.first?.id
        }
        messages = next
        if !showingSessions { refreshWindows() }
    }

    private func priority(_ message: PetMessage) -> Int {
        if message.session?.phase == .approval { return 2 }
        return message.kind == .waiting || message.kind == .error ? 1 : 0
    }

    private func navigate(by step: Int) {
        guard messages.count > 1, let index = messages.firstIndex(where: { $0.id == selectedID }) else { return }
        selectedID = messages[(index + step + messages.count) % messages.count].id
        refreshWindows()
    }

    private func refreshWindows() {
        let showPet = shown && screen != nil
        if showPet, !petPanel.isVisible { petPanel.orderFrontRegardless() }
        updateRendering()
        guard showPet else {
            setCardShown(false, immediately: true)
            petPanel.orderOut(nil)
            return
        }
        if !showingSessions {
            guard let index = messages.firstIndex(where: { $0.id == selectedID }) else {
                setCardShown(false)
                return
            }
            bubble.update(messages[index], position: index + 1, total: messages.count)
        }
        if cardPanel.contentView !== currentCard { cardPanel.contentView = currentCard }
        positionCard()
        setCardShown(true)
    }

    private func setCardShown(_ value: Bool, immediately: Bool = false) {
        if !value { (cardPanel.contentView as? DraggableCardView)?.cancelMove() }
        guard cardShown != value || (immediately && cardPanel.isVisible) else {
            reportVisibleMessage()
            return
        }
        cardShown = value
        cardReady = false
        transition += 1
        let current = transition
        cardPanel.ignoresMouseEvents = true
        if value, !cardPanel.isVisible {
            cardPanel.alphaValue = 0
            cardPanel.orderFrontRegardless()
        }
        reportVisibleMessage()
        let finish = { [weak self] in
            guard let self, transition == current else { return }
            if value {
                cardReady = true
                cardPanel.ignoresMouseEvents = false
            } else {
                cardPanel.orderOut(nil)
            }
            reportVisibleMessage()
        }
        let alpha: CGFloat = value ? 1 : 0
        if immediately || NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            cardPanel.alphaValue = alpha
            finish()
        } else {
            NSAnimationContext.runAnimationGroup { context in
                context.duration = value ? 0.18 : 0.14
                cardPanel.animator().alphaValue = alpha
            } completionHandler: {
                finish()
            }
        }
    }

    func windowDidChangeOcclusionState(_ notification: Notification) {
        if (notification.object as? NSWindow) === petPanel {
            updateRendering()
        } else {
            reportVisibleMessage()
        }
    }

    private func updateRendering() {
        let visible = shown && screen != nil && petPanel.isVisible && petPanel.occlusionState.contains(.visible)
        guard rendering != visible else { return }
        rendering = visible
        avatar.setRenderingEnabled(visible)
        badge.setRenderingEnabled(visible)
    }

    private func reportVisibleMessage() {
        let visible = !showingSessions && bubble.dragCenter == nil && cardReady && cardPanel.isVisible
            && cardPanel.occlusionState.contains(.visible)
        let id = visible ? selectedID : nil
        guard reportedID != id else { return }
        reportedID = id
        center.setVisibleID(id)
    }
}
