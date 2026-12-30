import Foundation

// Run from the repository root:
//   swiftc -swift-version 5 Sources/Agent.swift Sources/IPC.swift Tests/AgentTests.swift -o "$TMPDIR/agent-tests"
//   "$TMPDIR/agent-tests"
//
// Uses throwaway sockets in the temporary directory, never the app's own.

@main
enum AgentTests {
    static let tests: [(String, () throws -> Void)] = [
        ("requests are validated", requestsAreValidated),
        ("requests and pictures cross the socket intact", roundTrip),
        ("bad messages never reach the app", badMessages),
        ("the socket is private and has one owner", socketOwnership),
        ("a client that leaves withdraws its gesture", abandonedGesture),
        ("a client can leave while a modal alert is up", abandonedDuringModalAlert),
        ("a gesture that times out is withdrawn", timedOutGesture),
        ("stopping withdraws the pending gesture", stopWithPendingGesture),
        ("only one gesture runs at a time", oneGestureAtATime),
        ("MCP: both protocol generations", mcpProtocol),
        ("MCP: malformed input", mcpMalformedInput),
        ("MCP: tool calls", mcpToolCalls),
        ("MCP: cancelling a call", mcpCancellation),
        ("commands as real processes", commands),
        ("killing the MCP process withdraws its gesture", killedProcess),
    ]

    static func main() throws {
        // The process tests run this same binary as the command-line tool.
        let args = CommandLine.arguments
        if args.count > 2, args[1] == "--cli" { exit(AgentCLI.run(Array(args.dropFirst(3)), directory: args[2])) }

        for (name, test) in tests {
            let before = failures
            try test()
            print(failures == before ? "ok    \(name)" : "FAIL  \(name)")
        }
        print(failures == 0 ? "All \(tests.count) tests passed." : "\(failures) checks failed.")
        exit(failures == 0 ? 0 : 1)
    }

    // MARK: Socket

    static func requestsAreValidated() {
        let tap = { AgentRequest(action: "tap", frame: $0, x: $1, y: $2) }
        for good in [
            AgentRequest(action: "status"), AgentRequest(action: "see"),
            tap("f1", 0, 0), tap("f1", 953, 1695), AgentRequest(action: "point", frame: "f1", x: 1, y: 2),
            AgentRequest(action: "swipe", frame: "f1", x: 0, y: 0, endX: 953, endY: 1695),
        ] { check(good.problem == nil, "\(good)") }
        for bad in [
            AgentRequest(action: ""), AgentRequest(action: "Tap", frame: "f1", x: 1, y: 1),
            AgentRequest(action: "status", x: 1), AgentRequest(action: "see", frame: "f1"),
            tap(nil, 1, 1), tap("", 1, 1), tap("a b", 1, 1), tap("a\n", 1, 1), tap(String(repeating: "f", count: 129), 1, 1),
            tap("f1", nil, 1), tap("f1", 954, 1), tap("f1", 1, 1696), tap("f1", -1, 1), tap("f1", 1, .min),
            AgentRequest(action: "tap", frame: "f1", x: 1, y: 1, endX: 2, endY: 2),
            AgentRequest(action: "swipe", frame: "f1", x: 1, y: 1),
            AgentRequest(action: "swipe", frame: "f1", x: 1, y: 1, endX: 1, endY: 1696),
        ] { check(bad.problem != nil, "\(bad)") }
    }

    static func roundTrip() throws {
        let app = try App()
        defer { app.close() }
        app.answer = { request in
            check(Thread.isMainThread, "handler runs on the main thread")
            return request.action == "see"
                ? AgentReply(ok: true, message: "Here", frame: "f1", png: picture)
                : AgentReply(ok: true, message: "\(request.x ?? -1),\(request.y ?? -1),\(request.endX ?? -1),\(request.endY ?? -1)")
        }
        let see = app.send(AgentRequest(action: "see")).wait()
        check(see.ok && see.frame == "f1" && see.png == picture, "picture survives")
        let swipe = app.send(AgentRequest(action: "swipe", frame: "f1", x: 1, y: 2, endX: 3, endY: 4)).wait()
        check(swipe.message == "1,2,3,4" && swipe.png == nil, "coordinates survive: \(swipe.message)")

        app.close()
        let closed = app.send(AgentRequest(action: "status")).wait()
        check(!closed.ok && closed.message.contains("isn't running"), "closed app: \(closed.message)")
    }

    static func badMessages() throws {
        let app = try App()
        defer { app.close() }
        app.answer = { _ in AgentReply(ok: true, message: "fine") }

        let outOfRange = Data(#"{"action":"tap","frame":"f1","x":5000,"y":1}"#.utf8)
        let reply = try app.sendRaw(framed(outOfRange))
        check(reply.range(of: Data(#""ok":false"#.utf8)) != nil, "out of range is refused with a reason")
        for junk in [
            framed(Data("not json".utf8)), framed(Data(#"{"action":1}"#.utf8)), framed(Data()),
            Data([0xff, 0xff, 0xff, 0xff, 0, 0, 0, 0]),
            framed(Data(#"{"action":"status"}"#.utf8), pngLength: 4),
        ] { try check(app.sendRaw(junk).isEmpty, "junk is dropped") }
        let doubled = framed(Data(#"{"action":"tap","frame":"f1","x":1,"y":1}"#.utf8))
        try check(app.sendRaw(doubled + doubled).isEmpty, "a second request on one connection is dropped")
        check(app.requests.isEmpty, "the app saw \(app.requests.count) bad requests")
        check(app.send(AgentRequest(action: "status")).wait().ok, "still serving")
    }

    static func socketOwnership() throws {
        let app = try App()
        defer { app.close() }
        app.answer = { _ in AgentReply(ok: true, message: "fine") }
        check(mode(app.directory) == 0o700 && mode(app.directory + "/agent.sock") == 0o600, "permissions")

        let second = AgentServer(directory: app.directory)
        check(throwsError { try second.start { _, _ in } }, "a second server is refused")
        check(app.send(AgentRequest(action: "status")).wait().ok, "and leaves the first one working")

        app.server.stop()
        check(!FileManager.default.fileExists(atPath: app.directory + "/agent.sock"), "stop removes the socket")
        // What a crash leaves behind: a socket file that nobody listens on.
        close(try AgentSocket.listen(app.directory))
        chmod(app.directory, 0o755)
        try app.start()
        check(app.send(AgentRequest(action: "status")).wait().ok, "restarts over a stale socket")
        check(mode(app.directory) == 0o700, "a loosened folder is made private again")

        let long = app.directory + "/" + String(repeating: "x", count: 100)
        check(throwsError { try AgentServer(directory: long).start { _, _ in } }, "a path too long for a socket")
        let link = app.directory + "/link"
        try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: app.directory)
        check(throwsError { try AgentServer(directory: link).start { _, _ in } }, "a symlinked folder is refused")
    }

    static func abandonedGesture() throws {
        let app = try App()
        defer { app.close() }
        let first = app.send(tap)
        spin { app.requests.count == 1 }
        check(app.server.gestureIsLive, "live while the client waits")
        first.call.cancel()
        // The main run loop has not turned since, so no callback can have run.
        check(!app.server.gestureIsLive && app.abandoned == 0, "dead at once, before the callback")
        spin { app.abandoned == 1 }

        let second = app.send(tap)
        spin { app.requests.count == 2 }
        app.replies[0](AgentReply(ok: true, message: "late"))
        check(app.server.gestureIsLive, "a late reply does not touch the next gesture")
        app.replies[1](AgentReply(ok: true, message: "second"))
        app.replies[1](AgentReply(ok: false, message: "twice"))
        check(second.wait().message == "second", "the next gesture gets its own reply")
        settle()
        check(app.abandoned == 1 && !app.server.gestureIsLive, "an answered gesture is not abandoned")
    }

    static func abandonedDuringModalAlert() throws {
        let app = try App()
        defer { app.close() }
        var pending: Pending?
        app.answer = { _ in
            // Like NSAlert.runModal(): the handler runs its own loop before it returns.
            pending?.call.cancel()
            spin { app.abandoned == 1 }
            return AgentReply(ok: true, message: "late")
        }
        pending = app.send(tap)
        spin { app.replies.count == 1 && app.abandoned == 1 }
        app.answer = { _ in AgentReply(ok: true, message: "next") }
        check(app.send(tap).wait().message == "next", "the next gesture is accepted")
    }

    static func timedOutGesture() throws {
        let app = try App(answerTimeout: 0.2)
        defer { app.close() }
        let reply = app.send(tap).wait()
        check(!reply.ok && reply.message.contains("in time"), "reply: \(reply.message)")
        spin { app.abandoned == 1 }
        check(!app.server.gestureIsLive, "no longer live")
    }

    static func stopWithPendingGesture() throws {
        let app = try App()
        defer { app.close() }
        let pending = app.send(tap)
        spin { app.requests.count == 1 }
        app.server.stop()
        check(!app.server.gestureIsLive, "dead at once")
        check(!pending.wait().ok, "the client is told")
        spin { app.abandoned == 1 }
        app.replies[0](AgentReply(ok: true, message: "late"))
        settle()
    }

    static func oneGestureAtATime() throws {
        let app = try App()
        defer { app.close() }
        let first = app.send(tap)
        spin { app.requests.count == 1 }
        let second = app.send(tap).wait()
        check(!second.ok && app.requests.count == 1, "the second is refused: \(second.message)")
        let status = app.send(AgentRequest(action: "status"))
        spin { app.requests.count == 2 }
        app.replies[1](AgentReply(ok: true, message: "ready"))
        check(status.wait().ok, "status still works meanwhile")
        app.replies[0](AgentReply(ok: true, message: "done"))
        check(first.wait().message == "done", "the first is unaffected")
    }

    // MARK: MCP

    static func mcpProtocol() throws {
        let client = Client(directory: temporaryDirectory())
        check(client.ask(#"{"jsonrpc":"2.0","id":1,"method":"tools/list"}"#).errorCode == -32602, "needs a protocol version")

        let discovered = client.ask(modern("server/discover", id: #""d""#))
        check(discovered["id"] as? String == "d", "string id")
        check(discovered.result["supportedVersions"] as? [String] == ["2026-07-28"], "versions")
        check(discovered.result["resultType"] as? String == "complete" && discovered.result["ttlMs"] is Int, "result fields")
        let names = (client.ask(modern("tools/list")).result["tools"] as? [[String: Any]])?.compactMap { $0["name"] as? String }
        check(names == ["move_status", "move_see", "move_point", "move_tap", "move_swipe"], "tools: \(names ?? [])")
        let future = client.ask(modern("tools/list", version: "2099-01-01"))
        check(future.errorCode == -32022, "unsupported version")
        check(client.ask(modern("ping")).errorCode == -32601, "ping is gone from the modern protocol")
        let listen = client.ask(modern("subscriptions/listen", id: "7"))
        check(listen["method"] as? String == "notifications/subscriptions/acknowledged" && listen["id"] == nil, "subscription")

        for (asked, given) in [("2025-06-18", "2025-06-18"), ("1999-01-01", "2025-11-25")] {
            let hello = client.ask(
                #"{"jsonrpc":"2.0","id":0,"method":"initialize","params":{"protocolVersion":"\#(asked)","capabilities":{}}}"#)
            check(hello.result["protocolVersion"] as? String == given, "handshake for \(asked)")
        }
        let listed = client.ask(#"{"jsonrpc":"2.0","id":9007199254740993,"method":"tools/list"}"#)
        check(listed["id"] as? Int == 9_007_199_254_740_993 && listed.result["tools"] != nil, "large id, no _meta")
        check(client.ask(#"{"jsonrpc":"2.0","id":2,"method":"resources/list"}"#).errorCode == -32601, "unknown method")
        client.server.receive(Data(#"{"jsonrpc":"2.0","method":"notifications/initialized"}"#.utf8))
        client.server.receive(Data(#"{"jsonrpc":"2.0","method":"no/such/notification"}"#.utf8))
        client.server.receive(Data(#"{"jsonrpc":"2.0","id":3,"result":{}}"#.utf8))
        check(client.lines.isEmpty, "notifications and stray responses get no answer")
    }

    static func mcpMalformedInput() throws {
        let app = try App()
        defer { app.close() }
        let client = Client(directory: app.directory)
        for (line, code) in [
            ("{", -32700), ("\u{1}", -32700), ("[]", -32600), ("42", -32600), (#"{"id":1,"method":"ping"}"#, -32600),
            (#"{"jsonrpc":"2.0","id":null,"method":"ping"}"#, -32600),
            (#"{"jsonrpc":"2.0","id":true,"method":"ping"}"#, -32600),
            (#"{"jsonrpc":"2.0","id":1.5,"method":"ping"}"#, -32600),
            (#"{"jsonrpc":"2.0","id":1}"#, -32600), (#"{"jsonrpc":"2.0","id":1,"method":"ping","params":[1]}"#, -32602),
        ] { check(client.ask(line).errorCode == code, line) }

        // A gesture without an id is a notification, and one cut off by the end of input may be incomplete.
        let gesture = modern("tools/call", id: "5", params: #""name":"move_tap","arguments":{"frame":"f1","x":1,"y":1}"#)
        client.server.receive(Data(gesture.replacingOccurrences(of: #""id":5,"#, with: "").utf8))
        let long = String(repeating: " ", count: 1 << 20) + gesture
        client.feed("\r\n\n" + long + "\n" + modern("server/discover", id: "6") + "\r\n" + gesture)
        check(client.next().errorCode == -32600, "an overlong line is refused")
        check(client.next()["id"] as? Int == 6, "and the next one still works")
        settle()
        check(app.requests.isEmpty && client.lines.isEmpty, "no gesture reached the app")
    }

    static func mcpToolCalls() throws {
        let app = try App()
        defer { app.close() }
        app.answer = {
            $0.action == "see" ? AgentReply(ok: true, message: "Screen", frame: "f1", png: picture)
                : AgentReply(ok: false, message: "Declined")
        }
        let client = Client(directory: app.directory)
        let see = client.ask(modern("tools/call", params: #""name":"move_see""#)).result
        let content = see["content"] as? [[String: Any]] ?? []
        check(content.first?["text"] as? String == "Screen\nframe: f1" && see["isError"] as? Bool == false, "text")
        check(content.last?["mimeType"] as? String == "image/png", "image type")
        check((content.last?["data"] as? String).flatMap { Data(base64Encoded: $0) } == picture, "image data")

        let good = #""name":"move_tap","arguments":{"frame":"f1","x":1.0,"y":1}"#
        check(client.ask(modern("tools/call", params: good)).result["isError"] as? Bool == true, "refusals are tool errors")
        check(app.requests.count == 2, "both reached the app")

        for arguments in [
            #"{"frame":"f1","x":true,"y":1}"#, #"{"frame":"f1","x":"1","y":1}"#, #"{"frame":"f1","x":1.5,"y":1}"#,
            #"{"frame":"f1","x":954,"y":1}"#, #"{"frame":"f1","x":1e99,"y":1}"#, #"{"frame":7,"x":1,"y":1}"#,
            #"{"x":1,"y":1}"#, #"{"frame":"f1","x":1,"y":1,"endX":2}"#, #"{"frame":"f1","x":1,"y":null}"#,
        ] {
            let result = client.ask(modern("tools/call", params: #""name":"move_tap","arguments":\#(arguments)"#)).result
            check(result["isError"] as? Bool == true, arguments)
        }
        check(client.ask(modern("tools/call", params: #""name":"move_exec""#)).errorCode == -32602, "unknown tool")
        check(client.ask(modern("tools/call", params: #""name":"move_see","arguments":[]"#)).errorCode == -32602, "array")
        check(app.requests.count == 2, "no invalid call reached the app")
    }

    static func mcpCancellation() throws {
        let app = try App()
        defer { app.close() }
        let client = Client(directory: app.directory)
        let gesture = #""name":"move_tap","arguments":{"frame":"f1","x":1,"y":1}"#
        client.server.receive(Data(modern("tools/call", id: "1", params: gesture).utf8))
        spin { app.requests.count == 1 }
        check(client.ask(modern("tools/call", id: "1", params: gesture)).errorCode == -32600, "id in use")
        client.server.receive(Data(#"{"jsonrpc":"2.0","method":"notifications/cancelled","params":{"requestId":"1"}}"#.utf8))
        check(app.server.gestureIsLive, "the string \"1\" is a different id")
        client.server.receive(Data(#"{"jsonrpc":"2.0","method":"notifications/cancelled","params":{"requestId":1}}"#.utf8))
        check(!app.server.gestureIsLive, "withdrawn")
        spin { app.abandoned == 1 }

        client.server.receive(Data(modern("tools/call", id: "1", params: gesture).utf8))
        spin { app.requests.count == 2 }
        app.replies[1](AgentReply(ok: true, message: "second"))
        let answer = client.next().result["content"] as? [[String: Any]]
        check(answer?.first?["text"] as? String == "second", "the id can be used again")
        settle()
        check(client.lines.isEmpty, "the cancelled call is never answered")
    }

    // MARK: Processes

    static func commands() throws {
        let app = try App()
        defer { app.close() }
        app.answer = {
            $0.action == "see" ? AgentReply(ok: true, message: "Screen", frame: "f1", png: picture)
                : AgentReply(ok: $0.action != "tap", message: $0.action, frame: "f2", png: picture)
        }
        let status = try app.command("status")
        check(status.code == 0 && status.output == Data("status\n".utf8) && status.errors.isEmpty, "status")
        let see = try app.command("see")
        check(see.code == 0 && see.output == picture && see.errors == "f1\n", "see")
        let swipe = try app.command("swipe", "f1", "1", "2", "3", "4")
        check(swipe.code == 0 && swipe.output == Data("swipe\n".utf8), "gestures print text only")
        let tap = try app.command("tap", "f1", "1", "2")
        check(tap.code == 1 && tap.output.isEmpty && tap.errors == "tap\n", "a refusal")
        let count = app.requests.count
        for bad in [[], ["nope"], ["see", "x"], ["tap", "f1", "1"], ["tap", "f1", "1", "x"], ["tap", "f1", "1", "1696"],
                    ["point", "f1", "1", "2", "3", "4"], ["mcp", "x"]] {
            try check(app.command(bad).code == 2, "usage: \(bad)")
        }
        check(app.requests.count == count, "bad usage never reaches the app")
        app.close()
        let closed = try app.command("status")
        check(closed.code == 1 && closed.output.isEmpty && !closed.errors.isEmpty, "closed app")
    }

    static func killedProcess() throws {
        let app = try App()
        defer { app.close() }
        let gesture = modern("tools/call", params: #""name":"move_tap","arguments":{"frame":"f1","x":1,"y":1}"#) + "\n"
        for (index, end) in [{ (p: Process, _: Pipe) in _ = kill(p.processIdentifier, SIGKILL) },
                             { (_: Process, input: Pipe) in input.fileHandleForWriting.closeFile() }].enumerated() {
            let (process, input) = (app.process(["mcp"]), Pipe())
            process.standardInput = input
            process.standardOutput = Pipe()
            try process.run()
            input.fileHandleForWriting.write(Data(gesture.utf8))
            spin { app.requests.count == index + 1 }
            check(app.server.gestureIsLive, "live")
            end(process, input)
            spin { app.abandoned == index + 1 }
            spin { !process.isRunning }
        }
    }
}

// MARK: - Helpers

let tap = AgentRequest(action: "tap", frame: "f1", x: 1, y: 1)
/// Larger than any socket or pipe buffer, with every byte value.
let picture = Data((0..<3_000_000).map { UInt8(truncatingIfNeeded: $0 &* 31 ^ $0 >> 8) })
var failures = 0

func check(_ condition: @autoclosure () throws -> Bool, _ what: String, line: Int = #line) rethrows {
    if try condition() { return }
    failures += 1
    print("  line \(line): \(what)")
}

func throwsError(_ work: () throws -> Void) -> Bool {
    do { try work(); return false } catch { return true }
}

/// Runs the main run loop until `condition` holds. Fails after five seconds.
func spin(line: Int = #line, until condition: () -> Bool) {
    let deadline = Date(timeIntervalSinceNow: 5)
    while !condition() {
        guard Date() < deadline else { return check(false, "timed out", line: line) }
        RunLoop.main.run(mode: .default, before: Date(timeIntervalSinceNow: 0.01))
    }
}

/// Leaves time for something that should not happen.
func settle() {
    let end = Date(timeIntervalSinceNow: 0.1)
    while Date() < end { RunLoop.main.run(mode: .default, before: end) }
}

func temporaryDirectory() -> String { NSTemporaryDirectory() + "ml-" + UUID().uuidString.prefix(8) }

func mode(_ path: String) -> Int? {
    try? FileManager.default.attributesOfItem(atPath: path)[.posixPermissions] as? Int
}

func framed(_ json: Data, pngLength: UInt32 = 0) -> Data {
    [UInt32(json.count), pngLength].reduce(into: Data()) { data, length in
        withUnsafeBytes(of: length.bigEndian) { data.append(contentsOf: $0) }
    } + json
}

func modern(_ method: String, id: String = "1", params: String = "", version: String = "2026-07-28") -> String {
    let meta = #""_meta":{"io.modelcontextprotocol/protocolVersion":"\#(version)","io.modelcontextprotocol/clientCapabilities":{}}"#
    return #"{"jsonrpc":"2.0","id":\#(id),"method":"\#(method)","params":{\#(params.isEmpty ? meta : meta + "," + params)}}"#
}

/// Stands in for the app: records requests, and answers them at once if `answer` is set.
final class App {
    let directory = temporaryDirectory()
    let server: AgentServer
    var answer: ((AgentRequest) -> AgentReply)?
    var requests: [AgentRequest] = []
    var replies: [(AgentReply) -> Void] = []
    var abandoned = 0

    init(answerTimeout: Double = 45) throws {
        server = AgentServer(directory: directory, answerTimeout: answerTimeout)
        server.onGestureAbandoned = { [unowned self] in abandoned += 1 }
        try start()
    }

    func start() throws {
        try server.start { [unowned self] request, reply in
            requests.append(request)
            replies.append(reply)
            if let answer { reply(answer(request)) }
        }
    }

    func close() {
        server.stop()
        settle()
        try? FileManager.default.removeItem(atPath: directory)
    }

    func send(_ request: AgentRequest) -> Pending { Pending(request, directory) }

    /// Sends raw bytes and returns whatever comes back before the server hangs up.
    func sendRaw(_ bytes: Data) throws -> Data {
        let fd = try AgentSocket.connect(directory)
        var received: Data?
        DispatchQueue.global().async {
            _ = AgentWire.write(bytes, to: fd, by: .max)
            var (all, chunk) = (Data(), [UInt8](repeating: 0, count: 4096))
            while true {
                var state = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
                poll(&state, 1, 5000)
                let count = read(fd, &chunk, chunk.count)
                guard count > 0 else { break }
                all.append(contentsOf: chunk[..<count])
            }
            Darwin.close(fd)
            DispatchQueue.main.async { received = all }
        }
        spin { received != nil }
        return received ?? Data()
    }

    func process(_ args: [String]) -> Process {
        let process = Process()
        process.executableURL = Bundle.main.executableURL
        process.arguments = ["--cli", directory] + args
        return process
    }

    func command(_ args: String...) throws -> (code: Int32, output: Data, errors: String) { try command(args) }

    func command(_ args: [String]) throws -> (code: Int32, output: Data, errors: String) {
        let (process, output, errors) = (process(args), Pipe(), Pipe())
        process.standardOutput = output
        process.standardError = errors
        try process.run()
        var result: (Data, Data)?
        DispatchQueue.global().async {
            let out = output.fileHandleForReading.readDataToEndOfFile()
            let err = errors.fileHandleForReading.readDataToEndOfFile()
            DispatchQueue.main.async { result = (out, err) }
        }
        spin { result != nil && !process.isRunning }
        return (process.terminationStatus, result?.0 ?? Data(), String(decoding: result?.1 ?? Data(), as: UTF8.self))
    }
}

final class Pending {
    let call = AgentCall()
    private var reply: AgentReply?

    init(_ request: AgentRequest, _ directory: String) {
        DispatchQueue.global().async { [self] in
            let reply = call.run(request, directory: directory)
            DispatchQueue.main.async { self.reply = reply }
        }
    }

    func wait(line: Int = #line) -> AgentReply {
        spin(line: line) { reply != nil }
        return reply ?? AgentReply(ok: false, message: "no reply")
    }
}

/// An MCP client in the same process. Everything is delivered on the main thread.
final class Client {
    private(set) var server: AgentMCP!
    var lines: [[String: Any]] = []

    init(directory: String) {
        server = AgentMCP(directory: directory) { line in
            let isOneLine = line.last == 10 && line.dropLast().firstIndex(of: 10) == nil
            let message = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any]
            DispatchQueue.main.async { [self] in
                check(isOneLine && message?["jsonrpc"] as? String == "2.0", "output is one JSON-RPC message per line")
                lines.append(message ?? [:])
            }
        }
    }

    func ask(_ line: String, line source: Int = #line) -> [String: Any] {
        server.receive(Data(line.utf8))
        return next(line: source)
    }

    func next(line: Int = #line) -> [String: Any] {
        spin(line: line) { !lines.isEmpty }
        return lines.isEmpty ? [:] : lines.removeFirst()
    }

    /// Runs the real read loop over `input`, ending with end of file.
    func feed(_ input: String) {
        let pipe = Pipe()
        DispatchQueue.global().async {
            pipe.fileHandleForWriting.write(Data(input.utf8))
            pipe.fileHandleForWriting.closeFile()
        }
        server.run(input: pipe.fileHandleForReading.fileDescriptor)
    }
}

extension [String: Any] {
    var result: [String: Any] { self["result"] as? [String: Any] ?? [:] }
    var errorCode: Int? { (self["error"] as? [String: Any])?["code"] as? Int }
}
