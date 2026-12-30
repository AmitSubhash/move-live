import AppKit
import Combine
import SwiftUI

/// The tablet's picture, turned to match how the tablet is held. Fills a view of the turned shape.
struct TurnedPage: View {
    let image: CGImage
    let turn: Turn
    let size: CGSize

    var body: some View {
        Image(decorative: image, scale: 1)
            .resizable().interpolation(.high)
            .frame(width: turn.sideways ? size.height : size.width, height: turn.sideways ? size.width : size.height)
            .rotationEffect(.degrees(Double(turn.quarters) * 90))
            .frame(width: size.width, height: size.height)
    }
}

/// What the audience sees: the page alone, as large as it fits.
struct PresentationView: View {
    @ObservedObject var session: Session

    var body: some View {
        ZStack {
            Color.black
            if let frame = session.frame {
                GeometryReader { area in
                    TurnedPage(image: frame.image, turn: session.turns, size: area.size)
                }
                .aspectRatio(session.turns.aspect, contentMode: .fit)
            } else {
                Text("Waiting for the Move").font(.title).foregroundStyle(.gray)
            }
        }
    }
}

/// Shows the page full screen on a second display. The window with the switches,
/// host name and agent prompts stays where it is.
final class Presenter: ObservableObject {
    /// Name of the display in use, or nil.
    @Published private(set) var display: String?
    /// The window the page must never cover.
    weak var controls: NSWindow?

    private let session: Session
    private var window: NSWindow?
    private var screenID: CGDirectDisplayID?
    private var awake: NSObjectProtocol?
    private var running: AnyCancellable?

    init(session: Session) {
        self.session = session
        let center = NotificationCenter.default
        _ = center.addObserver(forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: nil) { [weak self] _ in
            self?.screensChanged()
        }
        _ = center.addObserver(forName: NSWindow.didChangeScreenNotification, object: nil, queue: nil) { [weak self] _ in
            self?.windowMoved()
        }
        _ = center.addObserver(forName: NSWindow.willCloseNotification, object: nil, queue: nil) { [weak self] note in
            if let self, note.object as? NSWindow === self.controls { self.stop() }
        }
        // Disconnecting, sleeping or locking the Mac ends the presentation with the mirror.
        running = session.$running.sink { [weak self] on in if !on { self?.stop() } }
    }

    /// Every display except the one with the controls.
    var choices: [NSScreen] { NSScreen.screens.filter { $0 != controls?.screen } }

    private static func id(of screen: NSScreen) -> CGDirectDisplayID? {
        screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID
    }

    func start(on screen: NSScreen) {
        guard session.running, let id = Self.id(of: screen) else { return }
        stop()
        let page = NSWindow(contentRect: screen.frame, styleMask: .borderless, backing: .buffered, defer: false)
        page.backgroundColor = .black
        page.hasShadow = false
        // Above the menu bar, the Dock and always-on-top windows: only the page reaches the wall.
        page.level = NSWindow.Level(rawValue: Int(CGShieldingWindowLevel()))
        page.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle, .fullScreenAuxiliary]
        let view = NSHostingView(rootView: PresentationView(session: session))
        view.sizingOptions = []
        page.contentView = view
        page.setFrame(screen.frame, display: true)
        page.orderFrontRegardless()
        window = page
        screenID = id
        // Writing on the tablet is not input to the Mac. Keep the projector from sleeping.
        awake = ProcessInfo.processInfo.beginActivity(options: [.idleDisplaySleepDisabled, .idleSystemSleepDisabled],
                                                      reason: "Presenting the Move")
        display = screen.localizedName
    }

    func stop() {
        guard let window else { return }
        // Order out instead of closing, so this never counts as the app's last window closing.
        window.orderOut(nil)
        self.window = nil
        screenID = nil
        if let awake { ProcessInfo.processInfo.endActivity(awake) }
        awake = nil
        display = nil
    }

    private func windowMoved() {
        objectWillChange.send()
        // On the same display the page would cover the only way to stop it.
        if let screenID, let screen = controls?.screen, Self.id(of: screen) == screenID { stop() }
    }

    private func screensChanged() {
        objectWillChange.send()
        guard let window, let screenID else { return }
        // A projector that goes away must not hand the page to whichever display is left.
        guard let screen = NSScreen.screens.first(where: { Self.id(of: $0) == screenID }) else { stop(); return }
        window.setFrame(screen.frame, display: true)
    }
}
