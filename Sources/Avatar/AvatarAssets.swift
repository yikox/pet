import WebKit

// A per-view origin. The model may supply data files, never the page or executable scripts.
@MainActor
final class AvatarAssets: NSObject, WKURLSchemeHandler, WKScriptMessageHandler {
    private let runtime: URL
    private let model: URL
    var didRender: ((String?) -> Void)?

    init(runtime: URL, model: URL) {
        self.runtime = runtime.resolvingSymlinksInPath()
        self.model = model.resolvingSymlinksInPath()
    }

    func resource(for url: URL) throws -> (URL, String) {
        guard url.scheme == "pet-local", url.host == "avatar" else { throw URLError(.badURL) }
        let path = url.path(percentEncoded: false)
        switch path {
        case "/index.html": return (runtime.appendingPathComponent("index.html"), "text/html")
        case "/live2dcubismcore.min.js", "/idle.js":
            return (runtime.appendingPathComponent(url.lastPathComponent), "application/javascript")
        case "/model.json": return (model, "application/json")
        default: break
        }

        let root: URL, relative: String, mime: String
        if path.hasPrefix("/assets/") {
            root = model.deletingLastPathComponent()
            relative = String(path.dropFirst("/assets/".count))
            switch url.pathExtension.lowercased() {
            case "png": mime = "image/png"
            case "moc3": mime = "application/octet-stream"
            case "json": mime = "application/json"
            default: throw URLError(.unsupportedURL)
            }
        } else if path.hasPrefix("/shaders/") {
            root = runtime.appendingPathComponent("shaders", isDirectory: true)
            relative = String(path.dropFirst("/shaders/".count))
            mime = "text/plain"
        } else {
            throw URLError(.unsupportedURL)
        }
        let file = root.appendingPathComponent(relative).standardizedFileURL.resolvingSymlinksInPath()
        guard file.path.hasPrefix(root.path + "/"), !relative.contains("\0") else {
            throw URLError(.noPermissionsToReadFile)
        }
        return (file, mime)
    }

    func webView(_ webView: WKWebView, start task: WKURLSchemeTask) {
        do {
            guard let url = task.request.url else { throw URLError(.badURL) }
            let (file, mime) = try resource(for: url)
            let data = try Data(contentsOf: file, options: .mappedIfSafe)
            let headers = ["Content-Type": mime, "Access-Control-Allow-Origin": "*", "Cache-Control": "no-store"]
            guard let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: headers)
                else { throw URLError(.badServerResponse) }
            task.didReceive(response)
            task.didReceive(data)
            task.didFinish()
        } catch {
            task.didFailWithError(error)
        }
    }

    func webView(_ webView: WKWebView, stop task: WKURLSchemeTask) {}

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        guard message.frameInfo.isMainFrame, let status = message.body as? String else { return }
        didRender?(status == "ready" ? nil : String(status.prefix(180)))
    }
}
