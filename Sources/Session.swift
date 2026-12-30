import AppKit
import Combine

private extension AgentReply {
    static func error(_ message: String) -> Self { Self(ok: false, message: message, frame: nil, png: nil) }
    static func text(_ message: String) -> Self { Self(ok: true, message: message, frame: nil, png: nil) }
}

struct Proposal {
    let touch: Touch
    let token: String
    let deadline: Date
    let answer: (AgentReply) -> Void
}

/// All decisions and state changes are serialized on the main thread. The SSH
/// queue never accepts a second gesture while one is awaiting visual feedback.
final class Session: ObservableObject {
    @Published private(set) var frame: ScreenFrame?
    @Published private(set) var token = UUID().uuidString
    @Published private(set) var refreshed: Date?
    @Published private(set) var running = false
    @Published private(set) var control = false
    @Published private(set) var sharing = false
    @Published private(set) var proposed: Proposal?
    @Published private(set) var pointer: Pixel?
    @Published private(set) var sending = false
    @Published private(set) var notice = ""
    @Published private(set) var problem = ""
    @Published private(set) var serverError = ""
    @Published var host = UserDefaults.standard.string(forKey: "MoveHost") ?? "rm-move-wifi"
    /// How the picture is turned on the Mac. Agents still receive the tablet's own portrait frame.
    @Published private(set) var turns = Turn(UserDefaults.standard.integer(forKey: "MoveTurns"))

    private let server = AgentServer()
    private let device = MoveDevice()
    private var lastChange = Date.distantPast
    private let io = DispatchQueue(label: "MoveLive.device", qos: .userInitiated)
    private var generation = 0
    private var inFlight = false
    private var nextPull = Date.distantPast
    private var nextClear = Date.distantPast
    private var replyAfterGesture: ((AgentReply) -> Void)?
    private var waitingReaders: [(AgentReply) -> Void] = []
    private var timer: Timer?
    private var lastRead: Date?

    func start() {
        server.onGestureAbandoned = { [weak self] in
            self?.proposed = nil
            self?.replyAfterGesture = nil
        }
        do {
            try server.start { [weak self] request, reply in
                guard let self else { reply(.error("Move Live closed.")); return }
                self.handle(request, reply: reply)
            }
        } catch { serverError = "Agent access unavailable: \(error.localizedDescription)" }
        timer = Timer.scheduledTimer(withTimeInterval: 0.05, repeats: true) { [weak self] _ in self?.refresh() }
        for name in [NSWorkspace.willSleepNotification, NSWorkspace.sessionDidResignActiveNotification] {
            NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(suspend(_:)), name: name, object: nil)
        }
    }

    func close() {
        pause()
        timer?.invalidate()
        server.stop()
        NSWorkspace.shared.notificationCenter.removeObserver(self)
    }

    func connect() {
        guard !running, MoveDevice.validHost(host) else { return }
        UserDefaults.standard.set(host, forKey: "MoveHost")
        running = true
        problem = ""
        nextPull = .distantPast
        refresh()
    }

    @objc private func suspend(_ notification: Notification) { pause() }

    func pause() {
        running = false
        generation += 1
        inFlight = false
        sending = false
        unavailable("")
        io.async { [device] in device.close() }
    }

    func setControl(_ on: Bool) {
        control = on && current
        if !control { decline() }
    }

    func turn() {
        turns = Turn(turns.quarters + 1)
        UserDefaults.standard.set(turns.quarters, forKey: "MoveTurns")
    }

    func setSharing(_ on: Bool) {
        sharing = on && current && serverError.isEmpty
        token = UUID().uuidString
        lastRead = nil
        pointer = nil
        decline()
        if !sharing {
            answerReaders(.error("Sharing stopped."))
            replyAfterGesture?(.error("Sharing stopped. Check the tablet before retrying."))
            replyAfterGesture = nil
        }
        show(sharing ? "Local clients can request this page." : "Agent access off.")
    }

    private var current: Bool {
        running && frame != nil && (refreshed?.timeIntervalSinceNow ?? -100) > -6
    }

    private func unavailable(_ reason: String) {
        control = false
        sharing = false
        lastRead = nil
        pointer = nil
        frame = nil
        refreshed = nil
        token = UUID().uuidString
        decline()
        answerReaders(.error("No current frame."))
        replyAfterGesture?(.error("No current frame. Check the tablet before retrying."))
        replyAfterGesture = nil
        problem = reason
        notice = ""
    }

    private func show(_ text: String, seconds: Double = 4) {
        notice = text
        nextClear = Date().addingTimeInterval(seconds)
    }

    private func refresh() {
        let now = Date()
        if now >= nextClear && (!notice.isEmpty || pointer != nil) { notice = ""; pointer = nil }
        if let proposed, now >= proposed.deadline { decline("Request expired.") }
        guard running else { return }
        if frame != nil && !current { unavailable("Connection stalled. Reconnecting…") }
        guard !inFlight, !sending, now >= nextPull else { return }
        inFlight = true
        // Follow strokes and page turns closely, then back off on a still page.
        nextPull = now.addingTimeInterval(now.timeIntervalSince(lastChange) < 2 ? 0.15 : 0.35)
        let version = generation, destination = host, previous = frame
        io.async {
            let result = Result { try self.device.capture(host: destination, previous: previous) }
            DispatchQueue.main.async {
                guard version == self.generation else { return }
                self.inFlight = false
                switch result {
                case .failure(let error):
                    self.unavailable(error.localizedDescription)
                    self.nextPull = Date().addingTimeInterval(2)
                case .success(let latest): self.present(latest)
                }
            }
        }
    }

    private func present(_ latest: ScreenFrame) {
        if frame?.digest != latest.digest {
            decline("Page changed. Request another view.")
            token = UUID().uuidString
            lastRead = nil
            pointer = nil
            frame = latest
            lastChange = Date()
        }
        refreshed = Date()
        problem = ""
    }

    private func answerReaders(_ result: @autoclosure () -> AgentReply) {
        guard !waitingReaders.isEmpty else { return }
        let readers = waitingReaders
        waitingReaders = []
        let answer = result()
        for reply in readers { reply(answer) }
    }

    private func snapshot(_ message: String) -> AgentReply {
        guard sharing, current, !sending, let frame else { return .error("No shared, current page.") }
        let png = frame.png()
        guard !png.isEmpty else { return .error("Could not encode the image.") }
        lastRead = Date()
        show("Agent viewed the page.")
        return AgentReply(ok: true, message: message, frame: token, png: png)
    }

    func handle(_ request: AgentRequest, reply: @escaping (AgentReply) -> Void) {
        if request.action == "status" {
            reply(.text("\(current ? "Live" : "No current page"). Sharing \(sharing ? "on" : "off"). Control \(control ? "on, approval required" : "off")."))
            return
        }
        guard sharing, current else { reply(.error("Turn on Agents in the connected Move Live window.")); return }
        if sending {
            // Never hand out the pre-touch frame or queue a second touch.
            guard request.action == "see", waitingReaders.count < AgentServer.maxConnections else {
                reply(.error("Touch in progress. Request a fresh view once it finishes."))
                return
            }
            waitingReaders.append(reply)
            return
        }
        if request.action == "see" { reply(snapshot("Current Move display.")); return }
        guard request.frame == token, let lastRead, lastRead.timeIntervalSinceNow > -60 else {
            reply(.error("Page changed or expired. Request a fresh view.")); return
        }
        guard proposed == nil, let x = request.x, let y = request.y, let start = Pixel(x, y) else {
            reply(.error("Pending action or invalid location.")); return
        }
        if request.action == "point" {
            pointer = start
            show("Agent pointer · Mac only", seconds: 8)
            reply(.text("Pointing on the Mac preview. The Move was not touched."))
            return
        }
        guard control else { reply(.error("Enable Control in Move Live to review gestures.")); return }
        let end: Pixel?
        if request.action == "swipe", let x = request.endX, let y = request.endY, let p = Pixel(x, y), p != start {
            end = p
        } else if request.action == "tap" { end = nil }
        else { reply(.error("Invalid gesture.")); return }
        pointer = nil
        proposed = Proposal(touch: Touch(start: start, end: end), token: token,
                            deadline: Date().addingTimeInterval(28), answer: reply)
        NSApp.requestUserAttention(.informationalRequest)
    }

    func decline(_ reason: String = "Gesture declined.") {
        guard let pending = proposed else { return }
        proposed = nil
        pending.answer(.error(reason))
    }

    func approve() {
        guard let pending = proposed else { return }
        guard sharing, pending.deadline > Date(), server.gestureIsLive else { decline("Request expired."); return }
        proposed = nil
        send(pending.touch, seen: pending.token, answer: pending.answer)
    }

    func send(_ touch: Touch, seen: String, answer: ((AgentReply) -> Void)? = nil) {
        guard control, current, !sending, proposed == nil, seen == token, let target = frame else {
            answer?(.error("Control off or page changed.")); return
        }
        // Invalidate any read already in the queue. Never let a pre-touch frame
        // stand in for the result, even if the visible page stays unchanged.
        generation += 1
        let version = generation
        inFlight = false
        sending = true
        token = UUID().uuidString
        pointer = nil
        lastRead = nil
        replyAfterGesture = answer
        let fromAgent = answer != nil
        io.async {
            // The user may have paused, or the requesting client may have quit
            // while a display read was finishing. Do not queue a touch past it.
            let allowed = DispatchQueue.main.sync {
                version == self.generation && self.control && self.current &&
                    (!fromAgent || (self.sharing && self.replyAfterGesture != nil && self.server.gestureIsLive))
            }
            guard allowed else {
                DispatchQueue.main.async {
                    guard version == self.generation else { return }
                    self.sending = false
                    self.answerReaders(.error("Gesture cancelled. Request a fresh view."))
                    self.replyAfterGesture?(.error("Gesture cancelled."))
                    self.replyAfterGesture = nil
                }
                return
            }
            let outcome = Result { try self.device.send(touch, on: target) }
            self.io.asyncAfter(deadline: .now() + 0.06) {
                guard DispatchQueue.main.sync(execute: { version == self.generation && self.running }) else { return }
                let result = Result { try self.device.capture(host: target.host, previous: target) }
                DispatchQueue.main.async {
                    guard version == self.generation else { return }
                    let callback = self.replyAfterGesture
                    self.replyAfterGesture = nil
                    self.sending = false
                    self.nextPull = Date().addingTimeInterval(0.1)
                    switch result {
                    case .failure(let error):
                        self.unavailable(error.localizedDescription)
                        callback?(.error("Could not confirm the result. Check the Move before retrying."))
                    case .success(let latest):
                        self.present(latest)
                        switch outcome {
                        case .failure(let error):
                            self.show(error.localizedDescription, seconds: 7)
                            callback?(.error(error.localizedDescription))
                            self.answerReaders(self.snapshot("Current Move display."))
                        case .success:
                            let message = latest.digest == target.digest ? "Touch sent. No visible change yet." : "Touch sent. Display changed."
                            self.show(message)
                            if let callback { self.waitingReaders.append(callback) }
                            self.answerReaders(self.snapshot(message))
                        }
                    }
                }
            }
        }
    }
}
