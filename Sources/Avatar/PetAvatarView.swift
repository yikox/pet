import AppKit
import UniformTypeIdentifiers
import WebKit

@MainActor
final class PetAvatarView: NSView, WKNavigationDelegate {
    private static let breathKey = "breathe"
    private let portraitView = NSImageView()
    private let openEyes: NSImage?
    private let closedEyes: NSImage?
    private var blinkTimer: Timer?
    private var web: WKWebView?
    private var renderingEnabled = false
    private let modelKey = "live2DModelPath"
    private let runtime = Bundle.main.url(forResource: "Live2D", withExtension: nil)

    override init(frame: NSRect) {
        openEyes = Self.bundledImage("WhaleGirl")
        closedEyes = Self.bundledImage("WhaleGirlBlink")
        super.init(frame: frame)
        portraitView.image = openEyes
        portraitView.imageAlignment = .alignCenter
        portraitView.imageScaling = .scaleProportionallyUpOrDown
        portraitView.wantsLayer = true
        portraitView.frame = bounds
        portraitView.autoresizingMask = [.width, .height]
        addSubview(portraitView)
        NSWorkspace.shared.notificationCenter.addObserver(
            self, selector: #selector(displayOptionsChanged(_:)),
            name: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil
        )
        if runtime != nil, let path = UserDefaults.standard.string(forKey: modelKey),
           FileManager.default.isReadableFile(atPath: path) {
            load(URL(fileURLWithPath: path), interactive: false)
        }
    }

    required init?(coder: NSCoder) { nil }

    deinit { blinkTimer?.invalidate() }

    private static func bundledImage(_ name: String) -> NSImage? {
        Bundle.main.url(forResource: name, withExtension: "png").flatMap(NSImage.init(contentsOf:))
    }

    func setRenderingEnabled(_ enabled: Bool) {
        renderingEnabled = enabled
        updateRendering()
    }

    @objc nonisolated private func displayOptionsChanged(_ notification: Notification) {
        DispatchQueue.main.async { [weak self] in self?.updateRendering() }
    }

    private func updateRendering() {
        let animate = renderingEnabled && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        if animate, web == nil, openEyes != nil {
            if portraitView.layer?.animation(forKey: Self.breathKey) == nil {
                // Scale uniformly and never grow past the aspect-fit bounds.
                let breath = CABasicAnimation(keyPath: "transform.scale")
                breath.fromValue = 1.0
                breath.toValue = 0.986
                breath.duration = 1.9
                breath.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                breath.autoreverses = true
                breath.repeatCount = .infinity
                portraitView.layer?.add(breath, forKey: Self.breathKey)
            }
            if closedEyes != nil, blinkTimer == nil { scheduleBlink(closing: true) }
        } else {
            portraitView.layer?.removeAnimation(forKey: Self.breathKey)
            blinkTimer?.invalidate()
            blinkTimer = nil
            if portraitView.image !== openEyes { portraitView.image = openEyes }
        }
        // Live2D needs one rendered frame to signal readiness; its loop can then be suspended.
        if portraitView.isHidden {
            web?.evaluateJavaScript("window.setPetVisible?.(\(animate))", completionHandler: nil)
        }
    }

    private func scheduleBlink(closing: Bool) {
        let delay = closing ? Double.random(in: 3.4...6.1) : Double.random(in: 0.09...0.13)
        let timer = Timer(fire: Date(timeIntervalSinceNow: delay), interval: 0, repeats: false) { [weak self] timer in
            MainActor.assumeIsolated {
                guard let self, self.blinkTimer === timer else { return }
                self.portraitView.image = closing ? self.closedEyes : self.openEyes
                self.scheduleBlink(closing: !closing)
            }
        }
        timer.tolerance = closing ? 0.15 : 0.01
        blinkTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    func chooseModel() {
        // Only the explicit menu command may bring up a file picker, never an incoming message.
        NSApp.activate()
        guard runtime != nil else {
            explain("当前是内置形象版", "要使用本地模型，请先按项目说明，用已获授权的 Cubism SDK for Web 构建 Live2D 版。消息提醒不需要 SDK。")
            return
        }
        let picker = NSOpenPanel()
        picker.allowedContentTypes = [.json]
        picker.message = "选择模型目录中的 .model3.json 文件。请保留同目录的模型、贴图和动作资源。"
        picker.prompt = "使用模型"
        guard picker.runModal() == .OK, let file = picker.url else { return }
        guard file.lastPathComponent.lowercased().hasSuffix(".model3.json") else {
            explain("请选择 .model3.json 文件", "动作和表情文件不能单独用作模型。")
            return
        }
        load(file, interactive: true)
    }

    func useDefaultAvatar() {
        removeModel()
        updateRendering()
    }

    private func removeModel() {
        UserDefaults.standard.removeObject(forKey: modelKey)
        guard let view = web else { return }
        web = nil
        view.evaluateJavaScript("window.setPetVisible?.(false)", completionHandler: nil)
        view.stopLoading()
        view.removeFromSuperview()
        portraitView.isHidden = false
    }

    private func load(_ file: URL, interactive: Bool) {
        guard let runtime else { return }
        removeModel()
        let assets = AvatarAssets(runtime: runtime, model: file)
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.setURLSchemeHandler(assets, forURLScheme: "pet-local")
        config.userContentController.add(assets, name: "avatar")
        let view = WKWebView(frame: bounds, configuration: config)
        view.autoresizingMask = [.width, .height]
        view.underPageBackgroundColor = .clear
        view.setValue(false, forKey: "drawsBackground")
        view.navigationDelegate = self
        view.alphaValue = 0
        addSubview(view)
        web = view
        updateRendering()
        assets.didRender = { [weak self, weak view] error in
            guard let self, let view, self.web === view else { return }
            if let error {
                self.useDefaultAvatar()
                if interactive { self.explain("无法显示 Live2D 模型", error) }
                return
            }
            UserDefaults.standard.set(file.path, forKey: self.modelKey)
            self.portraitView.isHidden = true
            view.alphaValue = 1
            self.updateRendering()
        }
        view.load(URLRequest(url: URL(string: "pet-local://avatar/index.html")!))
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        if webView === web { useDefaultAvatar() }
    }

    private func explain(_ title: String, _ detail: String) {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = detail
        alert.runModal()
    }
}
