import Darwin
import Foundation

// Only the synchronous helper may send this frame. Ordinary session events
// never contain decisions, tool arguments, paths or free-form model input.
struct HookReview: Codable {
    enum Origin: Codable {
        case codex(CodexEvent)
        case antigravity(id: UUID, call: String, step: Int)
    }

    struct Summary: Codable, Equatable {
        let kind: String
        var area: String?
        var ext: String?
        var offset: Int?
        var limit: Int?

        static let areas = ["doc", "docs", "test", "tests", "src", "sources", "project"]
        static let extensions = ["swift", "m", "mm", "h", "c", "cpp", "js", "jsx", "ts", "tsx", "java", "kt",
                                 "py", "go", "rb", "rs", "md", "txt"]

        var valid: Bool {
            switch kind {
            case "read":
                guard let area, Self.areas.contains(area), let ext, Self.extensions.contains(ext) else { return false }
                if offset == nil && limit == nil { return true }
                guard let offset, let limit else { return false }
                return (1...10_000_000).contains(offset) && (1...2000).contains(limit)
            case "pwd", "list": return area == nil && ext == nil && offset == nil && limit == nil
            default: return false
            }
        }
    }

    let request: UUID
    let origin: Origin
    let summary: Summary

    var valid: Bool {
        guard summary.valid else { return false }
        switch origin {
        case .codex(let event):
            return event.valid && event.kind == .approval && event.owner != nil && summary.offset == nil
        case .antigravity(_, let call, let step):
            return step >= 0 && !call.isEmpty && call.utf8.count <= 256 &&
                call.rangeOfCharacter(from: .controlCharacters) == nil
        }
    }

    // Pet and petctl are ad-hoc signed. Pin the *running* peer to the sibling
    // executable of this installation, not a bundle ID supplied by the caller.
    static func sibling(_ name: String, on fd: Int32) -> Bool {
        var pid: pid_t = 0
        var size = socklen_t(MemoryLayout.size(ofValue: pid))
        func executable(_ pid: pid_t) -> String? {
            var path = [CChar](repeating: 0, count: Int(MAXPATHLEN) * 4)
            guard proc_pidpath(pid, &path, UInt32(path.count)) > 0 else { return nil }
            return String(cString: path)
        }
        guard getsockopt(fd, SOL_LOCAL, LOCAL_PEERPID, &pid, &size) == 0, pid > 1,
              let peer = executable(pid), let own = executable(getpid()) else { return false }
        return peer == (own as NSString).deletingLastPathComponent + "/" + name
    }
}
