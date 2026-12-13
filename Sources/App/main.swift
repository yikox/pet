import AppKit

@MainActor
private final class PetApplication: NSObject, NSApplicationDelegate {
    private let center = MessageCenter()
    private lazy var sessions = SessionCenter(center: center)
    private lazy var server = MessageServer(center: center, sessions: sessions)
    private var desktop: PetDesktop?
    private lazy var termination = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)

    func applicationDidFinishLaunching(_ notification: Notification) {
        do {
            try server.start()
            signal(SIGTERM, SIG_IGN)
            termination.setEventHandler { NSApp.terminate(nil) }
            termination.resume()
            desktop = PetDesktop(center: center, sessions: sessions)
        } catch {
            let alert = NSAlert()
            alert.alertStyle = .critical
            alert.messageText = "Pet 无法启动提醒服务"
            alert.informativeText = "请确认没有其他 Pet 实例正在运行，再重新打开 Pet。\n\n\(error.localizedDescription)"
            alert.addButton(withTitle: "退出 Pet")
            NSApp.activate()
            alert.runModal()
            NSApp.terminate(nil)
        }
    }

    func applicationDidChangeScreenParameters(_ notification: Notification) {
        desktop?.restorePosition()
    }

    func applicationWillTerminate(_ notification: Notification) {
        server.stop()
    }
}

MainActor.assumeIsolated {
    let app = NSApplication.shared
    let delegate = PetApplication()
    app.setActivationPolicy(.accessory)
    app.delegate = delegate
    withExtendedLifetime(delegate) { app.run() }
}
