import Darwin
import Dispatch
import Foundation

@MainActor
final class MessageServer {
    private let center: MessageCenter
    private let sessions: SessionCenter
    private let writes = DispatchQueue(label: "local.pet.dsh.writes", qos: .userInitiated)
    private var listener: Listener?

    init(center: MessageCenter, sessions: SessionCenter) {
        self.center = center
        self.sessions = sessions
    }

    func start() throws {
        guard listener == nil else { return }
        let running = try Listener()
        running.source.setEventHandler { [weak self, weak running] in
            guard let self, let running, self.listener === running else { return }
            self.acceptClients(on: running)
        }
        listener = running
        running.source.resume()
    }

    func stop() {
        let running = listener
        listener = nil
        sessions.hooks.disconnect()
        sessions.disconnect()
        running?.stop()
    }

    private func acceptClients(on running: Listener) {
        // Limit work per main queue event and leave slow peers to background workers.
        for _ in 0..<32 {
            let fd = Darwin.accept(running.fd, nil, nil)
            if fd < 0 {
                if errno == EINTR { continue }
                return
            }
            guard running.clients.count < 32 else {
                Darwin.close(fd)
                continue
            }
            do {
                try LocalMessageTransport.configure(fd)
                try LocalMessageTransport.verifyPeer(fd)
            } catch {
                Darwin.close(fd)
                continue
            }
            running.clients.insert(fd)
            handle(fd, on: running)
        }
    }

    private func handle(_ fd: Int32, on running: Listener) {
        let deadline = DispatchTime.now() + LocalMessageTransport.timeout
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let request = Result { try LocalMessageTransport.receive(MessageRequest.self, from: fd, until: deadline) }
            let trusted = (try? request.get()).map { value in
                if case .connectDSH = value { return DSHApprovals.trustedPeer(fd) }
                if case .review = value { return HookReview.sibling("petctl", on: fd) }
                return false
            } ?? false
            DispatchQueue.main.async { [weak self] in
                guard let self, self.listener === running, DispatchTime.now() < deadline else {
                    running.closeClient(fd)
                    return
                }
                let reply: MessageReply
                do {
                    let value = try request.get()
                    if case .connectDSH = value {
                        self.attachSessions(fd, on: running, trusted: trusted)
                        return
                    }
                    if case .review(let review) = value, trusted, review.valid {
                        self.review(review, from: fd, on: running)
                        return
                    }
                    reply = self.apply(value)
                } catch LocalMessageError.invalidFrame {
                    reply = .rejected(.malformed)
                } catch {
                    running.closeClient(fd)
                    return
                }
                DispatchQueue.global(qos: .userInitiated).async {
                    // A peer may exit after sending. Never log its message body.
                    try? LocalMessageTransport.send(reply, to: fd, until: deadline)
                    DispatchQueue.main.async { running.closeClient(fd) }
                }
            }
        }
    }

    private func apply(_ request: MessageRequest) -> MessageReply {
        if let rejection = request.rejection { return .rejected(rejection) }
        switch request {
        case let .show(id, kind, source, text):
            center.upsert(id: id, kind: kind, source: source, text: text)
        case let .dismiss(id):
            center.dismiss(id: id)
        case let .codex(event):
            sessions.codex.receive(event)
        case let .antigravity(event):
            sessions.antigravity.receive(event)
        case .connectDSH, .review:
            return .rejected(.malformed) // Not ordinary notification requests.
        }
        return .accepted
    }

    private func review(_ request: HookReview, from fd: Int32, on running: Listener) {
        // A synchronous hook never sends a second frame. EOF or extra input
        // invalidates the request while the model is working.
        let watch = DispatchSource.makeReadSource(fileDescriptor: fd, queue: .main)
        watch.setEventHandler { [weak self] in self?.sessions.hooks.disconnect(request.request) }
        watch.setCancelHandler { running.closeClient(fd) }
        watch.resume()
        sessions.hooks.start(request) { [weak self] grant in
            defer { watch.cancel() }
            var byte: UInt8 = 0
            guard self?.listener === running, Darwin.recv(fd, &byte, 1, MSG_PEEK) < 0, errno == EWOULDBLOCK else {
                return false
            }
            // Commit the tiny reply on the same queue as revocation. The fd is
            // nonblocking; never queue a grant behind another client's writes.
            let reply: MessageReply = grant ? .allowOnce(request.request) : .accepted
            do { try LocalMessageTransport.send(reply, to: fd, until: .now() + .milliseconds(2)); return true }
            catch { return false }
        }
    }

    // The DSH plugin keeps one private, bidirectional stream. Snapshots double as
    // heartbeats; wait off-main and do not enqueue another until this one is applied.
    private func attachSessions(_ fd: Int32, on running: Listener, trusted: Bool) {
        guard sessions.send == nil else { running.closeClient(fd); return }
        sessions.send = { [writes] request in
            // A concurrent EOF may release the reader's descriptor before send runs.
            let writer = fcntl(fd, F_DUPFD_CLOEXEC, 0)
            guard writer >= 0 else { Darwin.shutdown(fd, SHUT_RDWR); return }
            // Approval and navigation frames can arrive together. Do not
            // interleave one frame's length with another frame's payload.
            writes.async {
                defer { Darwin.close(writer) }
                do {
                    try LocalMessageTransport.send(request, to: writer, until: .now() + LocalMessageTransport.timeout)
                } catch { Darwin.shutdown(writer, SHUT_RDWR) }
            }
        }
        if trusted { sessions.approvals.send = sessions.send }
        readSnapshot(fd, on: running)
    }

    private func readSnapshot(_ fd: Int32, on running: Listener) {
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let next = try? LocalMessageTransport.receive(SessionSnapshot.self, from: fd, until: .now() + .seconds(55))
            DispatchQueue.main.async { [weak self] in
                guard let self, self.listener === running, let next, next.valid else {
                    if self?.listener === running { self?.sessions.disconnect() }
                    running.closeClient(fd)
                    return
                }
                self.sessions.receive(next)
                self.readSnapshot(fd, on: running)
            }
        }
    }

    // Listener state is confined to the main queue. Workers capture it only to
    // dispatch back to main, and never close a descriptor that stop may shut down.
    private final class Listener: @unchecked Sendable {
        let fd: Int32
        let source: DispatchSourceRead
        var clients: Set<Int32> = []
        private let endpoint: LocalMessageEndpoint
        private var lockFD: Int32?

        init() throws {
            let endpoint = try LocalMessageEndpoint()
            if mkdir(endpoint.directory, 0o700) == 0 {
                guard chmod(endpoint.directory, 0o700) == 0 else {
                    throw LocalMessageError.system("Set message directory permissions", errno)
                }
            } else if errno != EEXIST {
                throw LocalMessageError.system("Create message directory", errno)
            }
            try endpoint.verifyDirectory()

            let lock = open(endpoint.lockPath, O_CREAT | O_RDWR | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC, 0o600)
            guard lock >= 0 else { throw LocalMessageError.system("Open message listener lock", errno) }
            var fd: Int32 = -1
            var bound = false
            var started = false
            defer {
                if !started {
                    if bound { unlink(endpoint.socketPath) }
                    if fd >= 0 { Darwin.close(fd) }
                    Darwin.close(lock)
                }
            }
            var info = stat()
            guard fstat(lock, &info) == 0 else { throw LocalMessageError.system("Inspect message listener lock", errno) }
            guard info.st_uid == geteuid(), info.st_mode & S_IFMT == S_IFREG, info.st_mode & 0o077 == 0 else {
                throw LocalMessageError.unsafeEndpoint
            }
            guard flock(lock, LOCK_EX | LOCK_NB) == 0 else {
                if errno == EWOULDBLOCK { throw LocalMessageError.alreadyRunning }
                throw LocalMessageError.system("Lock message listener", errno)
            }
            guard fchmod(lock, 0o600) == 0 else {
                throw LocalMessageError.system("Set message listener lock permissions", errno)
            }
            // The lock file is never unlinked, so concurrent starts lock the same inode.
            // Only its holder may replace a socket left behind by a crashed instance.
            if lstat(endpoint.socketPath, &info) == 0 {
                guard info.st_uid == geteuid(), info.st_mode & S_IFMT == S_IFSOCK else {
                    throw LocalMessageError.unsafeEndpoint
                }
                guard unlink(endpoint.socketPath) == 0 else {
                    throw LocalMessageError.system("Remove stale message socket", errno)
                }
            } else if errno != ENOENT {
                throw LocalMessageError.system("Inspect message socket", errno)
            }
            fd = try LocalMessageTransport.makeSocket()
            guard try endpoint.withAddress({ Darwin.bind(fd, $0, $1) }) == 0 else {
                throw LocalMessageError.system("Bind message socket", errno)
            }
            bound = true
            guard chmod(endpoint.socketPath, 0o600) == 0 else {
                throw LocalMessageError.system("Set message socket permissions", errno)
            }
            guard Darwin.listen(fd, 32) == 0 else { throw LocalMessageError.system("Listen for local messages", errno) }

            self.fd = fd
            self.endpoint = endpoint
            self.lockFD = lock
            self.source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: .main)
            source.setCancelHandler { [fd] in Darwin.close(fd) }
            started = true
        }

        deinit { stop() }

        func stop() {
            guard let lockFD else { return }
            self.lockFD = nil
            source.cancel()
            unlink(endpoint.socketPath)
            Darwin.close(lockFD)
            for fd in clients { Darwin.shutdown(fd, SHUT_RDWR) }
        }

        func closeClient(_ fd: Int32) {
            clients.remove(fd)
            Darwin.close(fd)
        }
    }
}
