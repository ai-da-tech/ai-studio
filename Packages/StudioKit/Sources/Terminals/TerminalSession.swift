import AppKit
import Environments
import Observation
import SwiftTerm

/// A shell in a terminal inside AI Studio: SwiftTerm's view over a pseudo-terminal running `launch`. The view is
/// kept with the session, so a tab switched away from and back keeps its screen, scrollback and program.
@MainActor
@Observable
public final class TerminalSession: Identifiable {
    public enum State: Equatable, Sendable {
        case running
        /// The shell ended, with its status when it exited rather than being killed.
        case ended(Int32?)
    }

    public let id = UUID()
    /// What the tab is called until the shell names it; and the name it goes back to.
    public let name: String
    /// What the shell calls itself (the window title it sets), if anything.
    public private(set) var title: String?
    /// The folder the shell reports being in (OSC 7), if it does.
    public private(set) var directory: String?
    public private(set) var state = State.running
    public let launch: ProcessLaunch

    @ObservationIgnored public private(set) lazy var view: LocalProcessTerminalView = makeView()
    @ObservationIgnored private var relay: Relay?
    @ObservationIgnored private var isDark: Bool?
    @ObservationIgnored private var font: NSFont?

    public init(name: String, launch: ProcessLaunch) {
        self.name = name
        self.launch = launch
    }

    /// The tab's text: the shell's own title where it sets one.
    public var displayTitle: String {
        guard let title, !title.trimmingCharacters(in: .whitespaces).isEmpty else { return name }
        return title
    }

    public var isRunning: Bool { state == .running }

    /// Starts the shell again in the same view, after it ended.
    public func restart() {
        guard !isRunning else { return }
        view.feed(text: "\r\n")
        start()
    }

    /// Ends the shell: a hang-up, as closing Terminal's window does.
    public func close() {
        if isRunning { view.terminate() }
    }

    /// How many columns the terminal has, once it is laid out.
    @ObservationIgnored public private(set) var columns = 0

    /// The terminal's text, a row the terminal wrapped — one that fills every column — joined to the next.
    public func screenText() -> String {
        Self.joined(String(decoding: view.getBufferAsData(), as: UTF8.self), columns: columns)
    }

    /// The buffer's rows with each wrapped row — one that fills every column — joined to the next.
    nonisolated static func joined(_ buffer: String, columns: Int) -> String {
        var text = ""
        for row in buffer.split(separator: "\n", omittingEmptySubsequences: false) {
            text += row
            if columns == 0 || row.count < columns { text += "\n" }
        }
        return text
    }

    /// Types `text` into the shell, as if pasted.
    public func send(_ text: String) {
        view.send(txt: text)
    }

    private func makeView() -> LocalProcessTerminalView {
        let view = LocalProcessTerminalView(frame: NSRect(x: 0, y: 0, width: 640, height: 320))
        let font = TerminalSettings.font
        self.font = font
        view.font = font
        apply(NSApp.effectiveAppearance, to: view)
        view.optionAsMetaKey = false
        let relay = Relay(session: self)
        self.relay = relay
        view.processDelegate = relay
        start(in: view)
        return view
    }

    /// Colours for a light or dark appearance. SwiftTerm takes fixed colours, so a change of appearance sets them again.
    public func use(_ appearance: NSAppearance) {
        apply(appearance, to: view)
        // And the font Settings has now, when it changed there.
        let font = TerminalSettings.font
        if font != self.font {
            self.font = font
            view.font = font
        }
    }

    private func apply(_ appearance: NSAppearance, to view: LocalProcessTerminalView) {
        let dark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        guard dark != isDark else { return }
        isDark = dark
        view.nativeBackgroundColor = dark ? NSColor(srgbRed: 0.118, green: 0.122, blue: 0.133, alpha: 1) : NSColor(srgbRed: 0.985, green: 0.985, blue: 0.99, alpha: 1)
        view.nativeForegroundColor = dark ? NSColor(white: 0.88, alpha: 1) : NSColor(white: 0.13, alpha: 1)
        view.caretColor = dark ? NSColor(srgbRed: 0.45, green: 0.62, blue: 1, alpha: 1) : NSColor(srgbRed: 0.16, green: 0.38, blue: 0.9, alpha: 1)
    }

    private func start(in view: LocalProcessTerminalView? = nil) {
        let view = view ?? self.view
        let environment = Terminal.getEnvironmentVariables(termName: "xterm-256color", trueColor: true)
            + Self.environment(for: launch, inherited: ProcessInfo.processInfo.environment)
        state = .running
        let execName = Self.execName(for: launch)
        view.startProcess(executable: launch.executable, args: execName == nil ? launch.arguments : [], environment: environment,
                          execName: execName, currentDirectory: launch.directory)
    }

    /// What the shell gets besides the terminal's own variables: AI Studio's name, this process's PATH unless the
    /// launch has one, the SSH agent and the temporary folder, then the launch's own, which win.
    nonisolated static func environment(for launch: ProcessLaunch, inherited: [String: String]) -> [String] {
        var environment = ["TERM_PROGRAM=AIStudio"]
        if launch.environment["PATH"] == nil, let path = inherited["PATH"] { environment.append("PATH=\(path)") }
        for name in ["SSH_AUTH_SOCK", "TMPDIR", "__CF_USER_TEXT_ENCODING"] {
            if let value = inherited[name] { environment.append("\(name)=\(value)") }
        }
        return environment + launch.environment.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }
    }

    /// A login shell's name starts with a dash, as Terminal starts it; nil for anything else.
    nonisolated static func execName(for launch: ProcessLaunch) -> String? {
        launch.arguments == ["-l"] ? "-" + (launch.executable as NSString).lastPathComponent : nil
    }

    fileprivate func ended(_ code: Int32?) {
        state = .ended(code)
        view.feed(text: "\r\n\u{1B}[2m[" + String(localized: "The shell ended.") + "]\u{1B}[0m\r\n")
    }

    fileprivate func titled(_ title: String) { self.title = title }
    fileprivate func moved(to directory: String?) { self.directory = directory }

    /// SwiftTerm's callbacks, on the main thread.
    private final class Relay: LocalProcessTerminalViewDelegate {
        weak var session: TerminalSession?
        init(session: TerminalSession) { self.session = session }

        func sizeChanged(source: LocalProcessTerminalView, newCols: Int, newRows: Int) {
            MainActor.assumeIsolated { session?.columns = newCols }
        }

        func setTerminalTitle(source: LocalProcessTerminalView, title: String) {
            MainActor.assumeIsolated { session?.titled(title) }
        }

        func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) {
            MainActor.assumeIsolated { session?.moved(to: directory) }
        }

        func processTerminated(source: TerminalView, exitCode: Int32?) {
            MainActor.assumeIsolated { session?.ended(exitCode) }
        }
    }
}
