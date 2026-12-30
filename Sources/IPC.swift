import Foundation

// MARK: - Messages

/// What an agent asks for. Coordinates are 0-based pixels on the unscaled 954 × 1696 screen.
struct AgentRequest: Codable {
    static let screenWidth = 954
    static let screenHeight = 1696

    /// One of `status`, `see`, `point`, `tap`, `swipe`.
    let action: String
    let frame: String?
    let x: Int?
    let y: Int?
    let endX: Int?
    let endY: Int?

    init(action: String, frame: String? = nil, x: Int? = nil, y: Int? = nil, endX: Int? = nil, endY: Int? = nil) {
        self.action = action
        self.frame = frame
        self.x = x
        self.y = y
        self.endX = endX
        self.endY = endY
    }

    /// `point`, `tap` and `swipe`: the requests that need a frame and run one at a time.
    var isGesture: Bool { ["point", "tap", "swipe"].contains(action) }

    /// Why the request is malformed, or nil. Whether the frame is still current is the app's call.
    var problem: String? {
        guard isGesture else {
            guard action == "status" || action == "see" else { return "Unknown action." }
            let bare = frame == nil && x == nil && y == nil && endX == nil && endY == nil
            return bare ? nil : "\(action) takes no arguments."
        }
        guard let frame, (1...128).contains(frame.utf8.count), frame.utf8.allSatisfy({ (0x21...0x7e).contains($0) }) else {
            return "\(action) needs the frame token that see returned."
        }
        guard Self.isOnScreen(x, y) else {
            return "\(action) needs x from 0 to \(Self.screenWidth - 1) and y from 0 to \(Self.screenHeight - 1)."
        }
        if action == "swipe" {
            return Self.isOnScreen(endX, endY) ? nil
                : "swipe needs endX from 0 to \(Self.screenWidth - 1) and endY from 0 to \(Self.screenHeight - 1)."
        }
        return endX == nil && endY == nil ? nil : "\(action) takes a single point."
    }

    private static func isOnScreen(_ x: Int?, _ y: Int?) -> Bool {
        guard let x, let y else { return false }
        return (0..<screenWidth).contains(x) && (0..<screenHeight).contains(y)
    }
}

struct AgentReply: Codable {
    let ok: Bool
    let message: String
    let frame: String?
    let png: Data?

    init(ok: Bool, message: String, frame: String? = nil, png: Data? = nil) {
        self.ok = ok
        self.message = message
        self.frame = frame
        self.png = png
    }
}

struct AgentError: LocalizedError {
    let errorDescription: String?

    init(_ message: String) { errorDescription = message }

    init(_ what: String, errno code: Int32) { self.init("\(what): \(String(cString: strerror(code))).") }
}

// MARK: - Server

/// Answers agents on a Unix socket that only this user can reach. Each connection carries one request.
///
/// Runs until `stop()`, which must be called before the object is thrown away.
final class AgentServer {
    typealias Handler = (AgentRequest, @escaping (AgentReply) -> Void) -> Void

    /// Called on the main thread when the client behind the current gesture leaves, cancels or times out
    /// before it was answered. Dismiss the prompt and leave the tablet alone.
    var onGestureAbandoned: (() -> Void)?

    /// Whether the client behind the current gesture is still connected and waiting. Main thread only.
    /// Check it after the user approves, immediately before touching the tablet.
    var gestureIsLive: Bool { gesture?.clientIsWaiting ?? false }

    static let maxConnections = 8

    private let directory: String
    private let answerTimeout: Double
    private let queue = DispatchQueue(label: "MoveLive.AgentServer", qos: .userInitiated)

    // Main thread only.
    private var gesture: Connection?

    // `queue` only.
    private var listener: DispatchSourceRead?
    private var lockFile: Int32 = -1
    private var generation = 0
    private var connectionCount = 0
    private var waiting: [Connection] = []

    init(directory: String = AgentSocket.directory, answerTimeout: Double = 45) {
        self.directory = directory
        self.answerTimeout = answerTimeout
    }

    /// Calls `handler` on the main thread for each well-formed request. Throws if another copy is listening.
    func start(_ handler: @escaping Handler) throws {
        try queue.sync {
            let lock = try AgentSocket.lock(directory)
            let socket: Int32
            do {
                socket = try AgentSocket.listen(directory)
            } catch {
                close(lock)
                throw error
            }
            lockFile = lock
            let source = DispatchSource.makeReadSource(fileDescriptor: socket, queue: queue)
            source.setEventHandler { self.accept(on: socket, handler) }
            source.setCancelHandler { close(socket) }
            source.activate()
            listener = source
        }
    }

    /// Stops listening and drops every unanswered request.
    func stop() {
        queue.sync {
            guard let listener else { return }
            AgentSocket.unlink(directory)
            listener.cancel()
            self.listener = nil
            generation += 1
            waiting.forEach { end($0, with: nil) }
            close(lockFile)
            lockFile = -1
        }
    }

    // MARK: Connections (on `queue`)

    private func accept(on socket: Int32, _ handler: @escaping Handler) {
        let fd = Darwin.accept(socket, nil, nil)
        guard fd >= 0 else { return }
        guard connectionCount < Self.maxConnections, AgentSocket.configure(fd), AgentSocket.peerIsSameUser(fd) else {
            close(fd)
            return
        }
        connectionCount += 1
        let accepted = generation
        DispatchQueue.global(qos: .userInitiated).async {
            let request = AgentWire.receiveRequest(from: fd, within: 5)
            self.queue.async {
                guard let request, accepted == self.generation else { return self.release(fd) }
                self.serve(fd, request, handler)
            }
        }
    }

    private func serve(_ fd: Int32, _ request: AgentRequest, _ handler: @escaping Handler) {
        let connection = Connection(fd, request, queue)
        // Nothing may follow the request, so anything readable now is a hangup or a broken client.
        connection.source.setEventHandler { self.end(connection, with: nil) }
        connection.source.setCancelHandler {
            guard let reply = connection.reply else { return self.release(fd) }
            DispatchQueue.global(qos: .userInitiated).async {
                _ = AgentWire.send(reply, to: fd, within: 10)
                self.queue.async { self.release(fd) }
            }
        }
        waiting.append(connection)
        connection.source.activate()

        if let problem = request.problem {
            end(connection, with: AgentReply(ok: false, message: problem))
            return
        }
        queue.asyncAfter(deadline: .now() + answerTimeout) { [weak connection] in
            guard let connection else { return }
            self.end(connection, with: AgentReply(ok: false, message: "Move Live did not answer in time."))
        }
        Self.onMain { self.deliver(connection, handler) }
    }

    /// Finishes a connection once; later calls for the same connection do nothing.
    private func end(_ connection: Connection, with reply: AgentReply?) {
        guard let index = waiting.firstIndex(where: { $0 === connection }) else { return }
        waiting.remove(at: index)
        connection.reply = reply
        connection.markEnded()
        connection.source.cancel()
        if connection.request.isGesture { Self.onMain { self.abandon(connection) } }
    }

    private func release(_ fd: Int32) {
        close(fd)
        connectionCount -= 1
    }

    // MARK: Requests (on the main thread)

    private func deliver(_ connection: Connection, _ handler: Handler) {
        guard connection.clientIsWaiting else { return }
        if connection.request.isGesture {
            if let gesture, !gesture.clientIsWaiting { abandon(gesture) }
            guard gesture == nil else {
                let busy = AgentReply(ok: false, message: "Move Live is still handling another gesture.")
                queue.async { self.end(connection, with: busy) }
                return
            }
            gesture = connection
        }
        handler(connection.request) { reply in
            Self.onMain {
                if self.gesture === connection { self.gesture = nil }
                self.queue.async { self.end(connection, with: reply) }
            }
        }
    }

    private func abandon(_ connection: Connection) {
        guard gesture === connection else { return }
        gesture = nil
        onGestureAbandoned?()
    }

    /// Runs in the common modes, so a client leaving still gets through while a sheet, menu or modal panel is up.
    private static func onMain(_ work: @escaping () -> Void) {
        if Thread.isMainThread { return work() }
        CFRunLoopPerformBlock(CFRunLoopGetMain(), CFRunLoopMode.commonModes.rawValue, work)
        CFRunLoopWakeUp(CFRunLoopGetMain())
    }
}

/// A client whose request has been read and which is waiting for its reply.
private final class Connection {
    let request: AgentRequest
    let source: DispatchSourceRead
    /// Set on the server's queue before `source` is cancelled.
    var reply: AgentReply?

    private let fd: Int32
    private let lock = NSLock()
    private var ended = false

    init(_ fd: Int32, _ request: AgentRequest, _ queue: DispatchQueue) {
        self.fd = fd
        self.request = request
        source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
    }

    /// Asks the kernel, so the answer is right even before the queue has noticed a hangup.
    var clientIsWaiting: Bool {
        lock.withLock {
            guard !ended else { return false }
            var state = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            return poll(&state, 1, 0) == 0
        }
    }

    /// The descriptor is closed only after this, so `clientIsWaiting` never polls a reused one.
    func markEnded() { lock.withLock { ended = true } }
}

// MARK: - Client

/// One request to the running app. `run` blocks its thread; `cancel` may come from any other.
final class AgentCall {
    private let lock = NSLock()
    private var fd: Int32 = -1
    private var cancelled = false

    func run(_ request: AgentRequest, directory: String) -> AgentReply {
        if let problem = request.problem { return AgentReply(ok: false, message: problem) }
        let fd: Int32
        do {
            fd = try AgentSocket.connect(directory)
        } catch {
            return AgentReply(ok: false, message: error.localizedDescription)
        }
        defer {
            lock.withLock {
                self.fd = -1
                close(fd)
            }
        }
        let proceed = lock.withLock {
            self.fd = fd
            return !cancelled
        }
        guard proceed else { return AgentReply(ok: false, message: "Cancelled.") }
        // Longer than the server's own limit, so its explanation arrives first.
        guard AgentWire.send(request, to: fd, within: 5), let reply = AgentWire.receiveReply(from: fd, within: 50) else {
            let caution = request.isGesture ? " Look at the screen before trying again." : ""
            return AgentReply(ok: false, message: "Move Live closed the connection without answering." + caution)
        }
        return reply
    }

    /// Hangs up, which withdraws the request from the app.
    func cancel() {
        lock.withLock {
            cancelled = true
            if fd >= 0 { shutdown(fd, SHUT_RDWR) }
        }
    }
}

// MARK: - Socket

enum AgentSocket {
    static let directory = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/Move Live/ipc").path

    /// Makes the directory private and takes the lock that marks the one running server.
    static func lock(_ directory: String) throws -> Int32 {
        try FileManager.default.createDirectory(
            atPath: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        var info = stat()
        guard lstat(directory, &info) == 0, info.st_mode & S_IFMT == S_IFDIR, info.st_uid == geteuid(),
              chmod(directory, 0o700) == 0
        else { throw AgentError("Move Live's agent folder is not a private folder that you own.") }

        let flags = O_CREAT | O_RDWR | O_EXLOCK | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC
        let fd = Darwin.open(directory + "/agent.lock", flags, 0o600)
        guard fd >= 0 else {
            let code = errno
            throw code == EWOULDBLOCK
                ? AgentError("Another copy of Move Live is already accepting agents.")
                : AgentError("Can't lock Move Live's agent folder", errno: code)
        }
        return fd
    }

    /// Call with the lock held: any socket already at the path is left over from a crash.
    static func listen(_ directory: String) throws -> Int32 {
        unlink(directory)
        let (fd, code) = try open(directory, Darwin.bind)
        guard code == 0 else { throw AgentError("Can't create Move Live's agent socket", errno: code) }
        guard chmod(path(directory), 0o600) == 0, Darwin.listen(fd, 8) == 0 else {
            let code = errno
            close(fd)
            throw AgentError("Can't listen for agents", errno: code)
        }
        return fd
    }

    static func connect(_ directory: String) throws -> Int32 {
        let (fd, code) = try open(directory, Darwin.connect)
        switch code {
        case 0: break
        case ENOENT, ECONNREFUSED: throw AgentError("Move Live isn't running, or isn't accepting agents.")
        default: throw AgentError("Can't reach Move Live", errno: code)
        }
        guard peerIsSameUser(fd) else {
            close(fd)
            throw AgentError("Move Live's agent socket belongs to another user.")
        }
        return fd
    }

    static func unlink(_ directory: String) { _ = Darwin.unlink(path(directory)) }

    static func configure(_ fd: Int32) -> Bool {
        var on: Int32 = 1
        return fcntl(fd, F_SETFD, FD_CLOEXEC) == 0
            && fcntl(fd, F_SETFL, O_NONBLOCK) == 0
            && setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size)) == 0
    }

    static func peerIsSameUser(_ fd: Int32) -> Bool {
        var user = uid_t()
        var group = gid_t()
        return getpeereid(fd, &user, &group) == 0 && user == geteuid()
    }

    private static func path(_ directory: String) -> String { directory + "/agent.sock" }

    /// A configured socket after `attach` (bind or connect), or the errno with the socket already closed.
    private static func open(
        _ directory: String, _ attach: (Int32, UnsafePointer<sockaddr>, socklen_t) -> Int32
    ) throws -> (fd: Int32, errno: Int32) {
        let path = path(directory)
        var address = sockaddr_un()
        let limit = MemoryLayout.size(ofValue: address.sun_path) - 1
        guard path.utf8.count <= limit else {
            throw AgentError("Your home folder's path is too long for Move Live's agent socket (limit \(limit) bytes).")
        }
        address.sun_family = sa_family_t(AF_UNIX)
        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: path.utf8) }

        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return (-1, errno) }
        let attached = configure(fd) && withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                attach(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) == 0
            }
        }
        guard attached else {
            let code = errno
            close(fd)
            return (-1, code)
        }
        return (fd, 0)
    }
}

// MARK: - Wire format

/// A message is two big-endian 32-bit lengths, then that much JSON and that much raw PNG.
enum AgentWire {
    static let maxRequest = 4 << 10
    static let maxReply = 64 << 10
    static let maxPNG = 16 << 20

    static func send(_ request: AgentRequest, to fd: Int32, within seconds: Double) -> Bool {
        send(request, png: nil, to: fd, within: seconds)
    }

    static func send(_ reply: AgentReply, to fd: Int32, within seconds: Double) -> Bool {
        send(AgentReply(ok: reply.ok, message: reply.message, frame: reply.frame), png: reply.png, to: fd, within: seconds)
    }

    static func receiveRequest(from fd: Int32, within seconds: Double) -> AgentRequest? {
        receive(AgentRequest.self, maxJSON: maxRequest, maxPNG: 0, from: fd, within: seconds)?.message
    }

    static func receiveReply(from fd: Int32, within seconds: Double) -> AgentReply? {
        guard let (reply, png) = receive(AgentReply.self, maxJSON: maxReply, maxPNG: maxPNG, from: fd, within: seconds)
        else { return nil }
        return AgentReply(ok: reply.ok, message: reply.message, frame: reply.frame, png: png)
    }

    /// Writes everything, to any kind of descriptor. False if the reader left or `deadline` (uptime ns) passed.
    static func write(_ data: Data, to fd: Int32, by deadline: UInt64) -> Bool {
        data.withUnsafeBytes { bytes in
            var done = 0
            while done < bytes.count {
                guard ready(fd, POLLOUT, by: deadline) else { return false }
                let count = Darwin.write(fd, bytes.baseAddress! + done, bytes.count - done)
                if count >= 0 {
                    done += count
                } else if errno != EINTR && errno != EAGAIN {
                    return false
                }
            }
            return true
        }
    }

    private static func send<T: Encodable>(_ message: T, png: Data?, to fd: Int32, within seconds: Double) -> Bool {
        guard let json = try? JSONEncoder().encode(message) else { return false }
        var head = Data(capacity: 8 + json.count)
        for length in [json.count, png?.count ?? 0] {
            withUnsafeBytes(of: UInt32(length).bigEndian) { head.append(contentsOf: $0) }
        }
        head.append(json)
        let deadline = deadline(in: seconds)
        guard write(head, to: fd, by: deadline) else { return false }
        return png.map { write($0, to: fd, by: deadline) } ?? true
    }

    private static func receive<T: Decodable>(
        _ type: T.Type, maxJSON: Int, maxPNG: Int, from fd: Int32, within seconds: Double
    ) -> (message: T, png: Data?)? {
        let deadline = deadline(in: seconds)
        guard let head = read(8, from: fd, by: deadline) else { return nil }
        let (jsonLength, pngLength) = head.withUnsafeBytes {
            (Int(UInt32(bigEndian: $0.loadUnaligned(fromByteOffset: 0, as: UInt32.self))),
             Int(UInt32(bigEndian: $0.loadUnaligned(fromByteOffset: 4, as: UInt32.self))))
        }
        guard jsonLength <= maxJSON, pngLength <= maxPNG,
              let json = read(jsonLength, from: fd, by: deadline),
              let message = try? JSONDecoder().decode(type, from: json)
        else { return nil }
        guard pngLength > 0 else { return (message, nil) }
        guard let png = read(pngLength, from: fd, by: deadline) else { return nil }
        return (message, png)
    }

    private static func read(_ count: Int, from fd: Int32, by deadline: UInt64) -> Data? {
        var data = Data(count: count)
        let complete = data.withUnsafeMutableBytes { bytes in
            var done = 0
            while done < count {
                guard ready(fd, POLLIN, by: deadline) else { return false }
                let received = Darwin.read(fd, bytes.baseAddress! + done, count - done)
                if received > 0 {
                    done += received
                } else if received == 0 || (errno != EINTR && errno != EAGAIN) {
                    return false
                }
            }
            return true
        }
        return complete ? data : nil
    }

    private static func ready(_ fd: Int32, _ event: Int32, by deadline: UInt64) -> Bool {
        while true {
            let now = DispatchTime.now().uptimeNanoseconds
            guard now < deadline else { return false }
            var state = pollfd(fd: fd, events: Int16(event), revents: 0)
            let result = poll(&state, 1, Int32(clamping: (deadline - now) / 1_000_000 + 1))
            if result > 0 { return true }
            if result < 0 && errno != EINTR { return false }
        }
    }

    private static func deadline(in seconds: Double) -> UInt64 {
        DispatchTime.now().uptimeNanoseconds + UInt64(seconds * 1_000_000_000)
    }
}
