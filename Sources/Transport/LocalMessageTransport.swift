import Darwin
import Dispatch
import Foundation

enum LocalMessageError: LocalizedError {
    case system(String, Int32)
    case unsafeEndpoint
    case addressTooLong
    case alreadyRunning
    case unavailable
    case wrongPeer
    case timeout
    case disconnected
    case invalidFrame

    var errorDescription: String? {
        switch self {
        case let .system(operation, code): "\(operation): \(String(cString: strerror(code)))"
        case .unsafeEndpoint: "The local message endpoint is not private to this user."
        case .addressTooLong: "The local message socket path is too long."
        case .alreadyRunning: "Another Pet message server is already running."
        case .unavailable: "Pet is not listening for messages. Open Pet and try again."
        case .wrongPeer: "The local message peer is not the current user."
        case .timeout: "The local message operation timed out."
        case .disconnected: "The local message connection closed before confirmation."
        case .invalidFrame: "The local message frame is invalid."
        }
    }
}

struct LocalMessageEndpoint {
    let directory: String
    var socketPath: String { directory + "/messages.sock" }
    var lockPath: String { directory + "/listener.lock" }

    init() throws {
        // Use Darwin's per-user directory, not the invoking process's TMPDIR.
        let size = confstr(_CS_DARWIN_USER_TEMP_DIR, nil, 0)
        guard size > 1 else { throw LocalMessageError.system("Find user temporary directory", errno) }
        var path = [CChar](repeating: 0, count: size)
        guard confstr(_CS_DARWIN_USER_TEMP_DIR, &path, size) == size else {
            throw LocalMessageError.system("Find user temporary directory", errno)
        }
        directory = URL(fileURLWithPath: String(cString: path), isDirectory: true)
            .appendingPathComponent("pet-messages-v1", isDirectory: true).path
    }

    func verifyDirectory() throws {
        var info = stat()
        guard lstat(directory, &info) == 0 else {
            if errno == ENOENT { throw LocalMessageError.unavailable }
            throw LocalMessageError.system("Inspect message directory", errno)
        }
        guard info.st_uid == geteuid(), info.st_mode & S_IFMT == S_IFDIR,
              info.st_mode & 0o777 == 0o700 else {
            throw LocalMessageError.unsafeEndpoint
        }
    }

    func withAddress<T>(_ body: (UnsafePointer<sockaddr>, socklen_t) -> T) throws -> T {
        var address = sockaddr_un()
        let path = socketPath.utf8CString
        guard path.count <= MemoryLayout.size(ofValue: address.sun_path) else {
            throw LocalMessageError.addressTooLong
        }
        let size = MemoryLayout<sockaddr_un>.size
        address.sun_family = sa_family_t(AF_UNIX)
        address.sun_len = UInt8(size)
        withUnsafeMutableBytes(of: &address.sun_path) { dest in
            path.withUnsafeBytes { dest.copyBytes(from: $0) }
        }
        return withUnsafePointer(to: &address) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { body($0, socklen_t(size)) }
        }
    }
}

enum LocalMessageTransport {
    // A four-byte big-endian length followed by one JSON value. The cap also
    // accommodates JSON escaping of the maximum legal text (up to 6x expansion).
    private static let maxFrameBytes = 128 * 1024
    static let timeout: DispatchTimeInterval = .seconds(3)

    static func makeSocket() throws -> Int32 {
        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw LocalMessageError.system("Create local socket", errno) }
        do {
            try configure(fd)
            return fd
        } catch {
            Darwin.close(fd)
            throw error
        }
    }

    static func configure(_ fd: Int32) throws {
        var noSignal: Int32 = 1
        guard fcntl(fd, F_SETFD, FD_CLOEXEC) == 0,
              fcntl(fd, F_SETFL, O_NONBLOCK) == 0,
              setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSignal, socklen_t(MemoryLayout<Int32>.size)) == 0
        else { throw LocalMessageError.system("Configure local socket", errno) }
    }

    static func verifyPeer(_ fd: Int32) throws {
        var uid: uid_t = 0
        var gid: gid_t = 0
        guard getpeereid(fd, &uid, &gid) == 0 else {
            throw LocalMessageError.system("Verify local message peer", errno)
        }
        guard uid == geteuid() else { throw LocalMessageError.wrongPeer }
    }

    static func sendRequest(_ request: MessageRequest, timeout: DispatchTimeInterval = LocalMessageTransport.timeout) throws {
        switch try exchange(request, timeout: timeout) {
        case .accepted: return
        case let .rejected(error): throw error
        case .allowOnce: throw LocalMessageError.invalidFrame
        }
    }

    static func review(_ request: HookReview) throws -> Bool {
        // Leave time for local revalidation before the host's 12-second limit.
        switch try exchange(.review(request), timeout: .seconds(10)) {
        case .accepted: return false
        case .allowOnce(let id) where id == request.request: return true
        default: throw LocalMessageError.invalidFrame
        }
    }

    private static func exchange(_ request: MessageRequest, timeout: DispatchTimeInterval) throws -> MessageReply {
        if let rejection = request.rejection { throw rejection }
        let endpoint = try LocalMessageEndpoint()
        try endpoint.verifyDirectory()
        let fd = try makeSocket()
        defer { Darwin.close(fd) }
        let deadline = DispatchTime.now() + timeout
        let connected = try endpoint.withAddress { Darwin.connect(fd, $0, $1) }
        if connected != 0 {
            var code = errno
            if code == EINPROGRESS || code == EINTR {
                try wait(fd, for: Int16(POLLOUT), until: deadline)
                var length = socklen_t(MemoryLayout<Int32>.size)
                guard getsockopt(fd, SOL_SOCKET, SO_ERROR, &code, &length) == 0 else {
                    throw LocalMessageError.system("Check local connection", errno)
                }
            }
            if code == ENOENT || code == ECONNREFUSED { throw LocalMessageError.unavailable }
            if code != 0 { throw LocalMessageError.system("Connect to Pet", code) }
        }
        try verifyPeer(fd)
        if case .review = request, !HookReview.sibling("Pet", on: fd) { throw LocalMessageError.wrongPeer }
        try send(request, to: fd, until: deadline)
        return try receive(MessageReply.self, from: fd, until: deadline)
    }

    static func send<T: Encodable>(_ value: T, to fd: Int32, until deadline: DispatchTime) throws {
        let payload = try JSONEncoder().encode(value)
        guard !payload.isEmpty, payload.count <= maxFrameBytes else { throw LocalMessageError.invalidFrame }
        var size = UInt32(payload.count).bigEndian
        try withUnsafeBytes(of: &size) { try writeAll($0, to: fd, until: deadline) }
        try payload.withUnsafeBytes { try writeAll($0, to: fd, until: deadline) }
    }

    static func receive<T: Decodable>(_ type: T.Type, from fd: Int32, until deadline: DispatchTime) throws -> T {
        let header = try readBytes(4, from: fd, until: deadline)
        let size = header.reduce(0) { ($0 << 8) | Int($1) }
        guard size > 0, size <= maxFrameBytes else { throw LocalMessageError.invalidFrame }
        let payload = try readBytes(size, from: fd, until: deadline)
        do {
            return try JSONDecoder().decode(type, from: payload)
        } catch {
            throw LocalMessageError.invalidFrame
        }
    }

    private static func readBytes(_ size: Int, from fd: Int32, until deadline: DispatchTime) throws -> Data {
        var data = Data(count: size)
        try data.withUnsafeMutableBytes { (buffer: UnsafeMutableRawBufferPointer) in
            var offset = 0
            while offset < size {
                try wait(fd, for: Int16(POLLIN), until: deadline)
                let count = Darwin.recv(fd, buffer.baseAddress! + offset, size - offset, 0)
                if count > 0 {
                    offset += count
                } else if count == 0 {
                    throw LocalMessageError.disconnected
                } else if errno != EINTR && errno != EWOULDBLOCK {
                    throw LocalMessageError.system("Read local message", errno)
                }
            }
        }
        return data
    }

    private static func writeAll(_ buffer: UnsafeRawBufferPointer, to fd: Int32, until deadline: DispatchTime) throws {
        var offset = 0
        while offset < buffer.count {
            try wait(fd, for: Int16(POLLOUT), until: deadline)
            let count = Darwin.send(fd, buffer.baseAddress! + offset, buffer.count - offset, 0)
            if count > 0 {
                offset += count
            } else if count == 0 {
                throw LocalMessageError.disconnected
            } else if errno != EINTR && errno != EWOULDBLOCK {
                throw LocalMessageError.system("Write local message", errno)
            }
        }
    }

    private static func wait(_ fd: Int32, for events: Int16, until deadline: DispatchTime) throws {
        var descriptor = pollfd(fd: fd, events: events, revents: 0)
        while true {
            let now = DispatchTime.now().uptimeNanoseconds
            guard now < deadline.uptimeNanoseconds else { throw LocalMessageError.timeout }
            let remaining = deadline.uptimeNanoseconds - now
            let milliseconds = Int32(clamping: (remaining - 1) / 1_000_000 + 1)
            let result = poll(&descriptor, 1, milliseconds)
            // Read/write handles hangup and pending bytes, including a final reply.
            if result > 0 { return }
            if result < 0 && errno != EINTR { throw LocalMessageError.system("Wait for local message", errno) }
        }
    }
}
