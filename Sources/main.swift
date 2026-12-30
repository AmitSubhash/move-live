import AppKit
import Combine
import SwiftUI

struct TabletView: View {
    @ObservedObject var session: Session
    @State private var dragToken: String?
    @State private var trail: (CGPoint, CGPoint)?

    private func indicator(_ start: CGPoint, _ end: CGPoint? = nil, tint: Color) -> some View {
        ZStack(alignment: .topLeading) {
            if let end {
                Path { path in path.move(to: start); path.addLine(to: end) }
                    .stroke(tint, style: StrokeStyle(lineWidth: 3, lineCap: .round, dash: [5, 4]))
                Circle().fill(tint).frame(width: 9, height: 9).position(end)
            }
            Circle().fill(tint.opacity(0.2)).stroke(tint, lineWidth: 3)
                .frame(width: 26, height: 26).shadow(color: .white, radius: 1).position(start)
        }.allowsHitTesting(false)
    }

    private func gesture(in size: CGSize) -> some Gesture {
        DragGesture(minimumDistance: 0)
            .onChanged { event in
                guard session.control, !session.sending, session.proposed == nil else { return }
                if dragToken == nil { dragToken = session.token }
                trail = (event.startLocation, event.location)
            }
            .onEnded { event in
                defer { trail = nil; dragToken = nil }
                guard let token = dragToken,
                      let start = session.turns.pixel(at: event.startLocation, in: size),
                      let end = session.turns.pixel(at: event.location, in: size) else { return }
                let isTap = hypot(event.translation.width, event.translation.height) < 6
                session.send(Touch(start: start, end: isTap ? nil : end), seen: token)
            }
    }

    var body: some View {
        GeometryReader { area in
            let size = area.size, turn = session.turns
            if let frame = session.frame {
                TurnedPage(image: frame.image, turn: turn, size: size)
                    .accessibilityLabel("Live Paper Pro Move display")
                    .contentShape(Rectangle())
                    .gesture(gesture(in: size))
                if let proposal = session.proposed {
                    let touch = proposal.touch
                    indicator(turn.point(of: touch.start, in: size), touch.end.map { turn.point(of: $0, in: size) }, tint: .orange)
                } else if let trail {
                    indicator(trail.0, trail.1, tint: .teal)
                } else if let dot = session.pointer {
                    indicator(turn.point(of: dot, in: size), tint: .blue)
                }
            }
        }
        .aspectRatio(session.turns.aspect, contentMode: .fit)
        .background(.white)
        .clipShape(RoundedRectangle(cornerRadius: 5))
        .shadow(color: .black.opacity(0.18), radius: 6, y: 2)
        .onChange(of: session.token) { _, _ in trail = nil; dragToken = nil }
    }
}

struct MainView: View {
    @ObservedObject var session: Session
    @ObservedObject var presenter: Presenter
    @State private var showAgentInfo = false
    @State private var showHostHelp = false

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                HStack(spacing: 6) {
                    Circle().fill(session.frame != nil ? Color.green : Color.secondary).frame(width: 7, height: 7)
                    Text(session.frame != nil ? "Live" : session.running ? "Waiting" : "Offline").fontWeight(.medium)
                }
                Spacer()
                Toggle("Control", isOn: Binding(get: { session.control }, set: session.setControl))
                    .disabled(session.frame == nil || session.sending)
                    .help("Send clicks and drags to the real Move. Agent touches still require approval.")
                Toggle("Agents", isOn: Binding(get: { session.sharing }, set: { on in
                    if on { showAgentInfo = true } else { session.setSharing(false) }
                }))
                .disabled(session.frame == nil || !session.serverError.isEmpty)
                .help(session.serverError.isEmpty ? "Let local clients request a current image and point on the Mac." : session.serverError)
                if session.running {
                    Button("Turn the picture", systemImage: "rotate.right") { session.turn() }
                        .labelStyle(.iconOnly).help("Turn the picture a quarter turn, for a tablet held sideways")
                    if presenter.display == nil {
                        Menu {
                            ForEach(presenter.choices, id: \.self) { screen in
                                Button(screen.localizedName) { presenter.start(on: screen) }
                            }
                        } label: { Label("Present", systemImage: "tv") }
                        .menuStyle(.button).menuIndicator(.hidden).labelStyle(.iconOnly).fixedSize()
                        .disabled(presenter.choices.isEmpty)
                        .help(presenter.choices.isEmpty ? "Connect a projector or second display to present."
                              : "Show only the page, full screen, on another display.")
                    } else {
                        Button("Stop presenting", systemImage: "tv.fill") { presenter.stop() }
                            .labelStyle(.iconOnly).buttonStyle(.borderedProminent)
                            .keyboardShortcut(".", modifiers: .command).help("Stop presenting (⌘.)")
                    }
                    Button("Disconnect", systemImage: "pause.fill") { session.pause() }
                        .labelStyle(.iconOnly).help("Disconnect and turn off agent access")
                }
            }
            .toggleStyle(.switch).controlSize(.small).padding(.horizontal, 16).frame(height: 46)
            Divider()
            ZStack {
                Color(nsColor: .underPageBackgroundColor)
                if session.frame != nil {
                    TabletView(session: session).padding(12)
                } else {
                    connection.padding(26)
                }
            }
            Divider()
            footer.frame(maxWidth: .infinity).padding(.horizontal, 12).frame(height: 54)
        }
        .frame(minWidth: 430, minHeight: 530)
        .alert("Share the Move with local agents?", isPresented: $showAgentInfo) {
            Button("Cancel", role: .cancel) {}
            Button("Share this session") { session.setSharing(true) }
        } message: {
            Text("While Agents is on, programs running as you can request the visible page, including menus and private documents. A chat may send it to its AI provider. Each agent tap or swipe needs Control and your approval. Disconnect to stop.")
        }
    }

    private var connection: some View {
        VStack(spacing: 18) {
            Image(systemName: "ipad").font(.system(size: 38, weight: .light))
                .foregroundStyle(.secondary).accessibilityHidden(true)
            Text(session.running ? "Waiting for your Move" : "Connect your Move").font(.title2.weight(.semibold))
            if session.running {
                if session.problem.isEmpty { ProgressView().controlSize(.small) }
                else { Text(session.problem).foregroundStyle(.secondary) }
                Button("Edit connection") { session.pause() }
            } else {
                Text("Use the SSH connection you already trust over Wi-Fi or USB.").foregroundStyle(.secondary)
                HStack {
                    TextField("SSH alias or user@host", text: $session.host).textFieldStyle(.roundedBorder)
                        .accessibilityLabel("SSH host")
                    Button("Connect") { session.connect() }.keyboardShortcut(.defaultAction)
                        .disabled(!MoveDevice.validHost(session.host))
                }.controlSize(.large)
                DisclosureGroup("Connection requirements", isExpanded: $showHostHelp) {
                    Text("Paper Pro Move, firmware 3.29.1.0. Use a trusted SSH key with an existing developer-mode connection. Enabling developer mode can erase the tablet. Back up before changing the device.")
                        .font(.callout).foregroundStyle(.secondary).padding(.top, 6)
                }.multilineTextAlignment(.leading)
            }
        }.frame(maxWidth: 330).multilineTextAlignment(.center)
    }

    @ViewBuilder private var footer: some View {
        if let proposal = session.proposed {
            HStack(spacing: 8) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(proposal.touch.end == nil ? "Agent requests a tap" : "Agent requests a swipe").font(.callout.bold())
                    let start = proposal.touch.start
                    let destination = proposal.touch.end.map { " to (\($0.x), \($0.y))" } ?? ""
                    Text("On Move: (\(start.x), \(start.y))\(destination)").font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Button("Deny") { session.decline() }.keyboardShortcut(.cancelAction)
                Button("Allow once") { session.approve() }.buttonStyle(.borderedProminent)
            }
        } else {
            VStack(spacing: 3) {
                if session.sending {
                    Text("Checking the Move…")
                } else if !session.notice.isEmpty {
                    Text(session.notice)
                } else if !session.serverError.isEmpty {
                    Text(session.serverError)
                } else if session.control {
                    Text("Click to tap or drag to swipe on the Move.")
                } else {
                    Text(session.sharing ? "Agents can view and point. Touch is off." : "View only · Agent access off")
                }
                let time = session.refreshed?.formatted(date: .omitted, time: .standard)
                if let display = presenter.display {
                    Text(["Presenting on \(display)", time].compactMap { $0 }.joined(separator: "  ·  "))
                        .monospacedDigit().lineLimit(1).foregroundStyle(.secondary)
                } else if let time {
                    Text("\(session.host)  ·  \(time)").monospacedDigit().foregroundStyle(.secondary)
                }
            }.font(.callout).multilineTextAlignment(.center)
        }
    }
}

final class ApplicationDelegate: NSObject, NSApplicationDelegate {
    let session = Session()
    private lazy var presenter = Presenter(session: session)
    private var window: NSWindow!
    private var turned: AnyCancellable?

    func applicationDidFinishLaunching(_ notification: Notification) {
        let menu = NSMenu()
        let appMenu = NSMenu()
        appMenu.addItem(withTitle: "Quit Move Live", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        let applicationItem = NSMenuItem()
        menu.addItem(applicationItem)
        applicationItem.submenu = appMenu
        let editMenu = NSMenu(title: "Edit")
        for (title, action, key) in [("Cut", "cut:", "x"), ("Copy", "copy:", "c"), ("Paste", "paste:", "v"), ("Select All", "selectAll:", "a")] {
            editMenu.addItem(withTitle: title, action: Selector(action), keyEquivalent: key)
        }
        let editItem = NSMenuItem()
        menu.addItem(editItem)
        editItem.submenu = editMenu
        NSApp.mainMenu = menu
        let height = min(860, (NSScreen.main?.visibleFrame.height ?? 850) - 74)
        let size = CGSize(width: max(430, (height - 124) * 9 / 16 + 24), height: height)
        window = NSWindow(contentRect: NSRect(origin: .zero, size: size),
                          styleMask: [.titled, .closable, .resizable, .miniaturizable], backing: .buffered, defer: false)
        window.title = "Move Live"
        window.minSize = NSSize(width: 430, height: 560)
        window.isReleasedWhenClosed = false
        window.setFrameAutosaveName("MoveLiveMain")
        let view = NSHostingView(rootView: MainView(session: session, presenter: presenter))
        view.sizingOptions = [.minSize]
        window.contentView = view
        window.center()
        window.makeKeyAndOrderFront(nil)
        presenter.controls = window
        turned = session.$turns.dropFirst().sink { [weak self] turn in
            guard let self else { return }
            self.reshape(from: self.session.turns, to: turn)
        }
        session.start()
    }

    /// Keep the picture the same size when it turns between upright and sideways.
    private func reshape(from old: Turn, to new: Turn) {
        guard old.sideways != new.sideways, !window.styleMask.contains(.fullScreen),
              let content = window.contentView?.frame.size else { return }
        let margin = CGSize(width: 24, height: 126)   // padding beside the page; toolbar, footer and dividers
        let width = min(content.width - margin.width, (content.height - margin.height) * old.aspect)
        var frame = window.frameRect(forContentRect: NSRect(x: 0, y: 0, width: width / old.aspect + margin.width,
                                                            height: width + margin.height))
        let visible = window.screen?.visibleFrame ?? window.frame
        frame.size.width = min(max(frame.width, window.minSize.width), visible.width)
        frame.size.height = min(max(frame.height, window.minSize.height), visible.height)
        // Keep the title bar where it is unless that would leave the screen.
        frame.origin.x = max(visible.minX, min(window.frame.minX, visible.maxX - frame.width))
        frame.origin.y = max(visible.minY, min(window.frame.maxY - frame.height, visible.maxY - frame.height))
        window.setFrame(frame, display: true, animate: true)
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
    func applicationWillTerminate(_ notification: Notification) { session.close() }
}

let arguments = CommandLine.arguments.dropFirst().filter { !$0.hasPrefix("-psn_") }
if !arguments.isEmpty { exit(AgentCLI.run(Array(arguments))) }
// A sleeping tablet can close the SSH pipe between two frame requests.
signal(SIGPIPE, SIG_IGN)
let application = NSApplication.shared
let delegate = ApplicationDelegate()
application.setActivationPolicy(.regular)
application.delegate = delegate
application.run()
