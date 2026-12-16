import AppKit
import Calls
import Observation
import StudioArt
import SwiftUI

/// Watches for calls: when an app that makes calls takes the microphone, a small panel offers to record it; a call
/// recorded that way stops by itself once the app lets the microphone go. During a recording the panel is the call's
/// assistant, as nimb's was: the transcript to select words from, and the agent's hints. It floats over the other
/// apps without taking the keyboard from them until it is clicked.
@MainActor
@Observable
final class CallWatcher {
    static let enabledKey = "calls.detect"

    /// The call app taking the microphone now, as seen twice in a row.
    private(set) var callApp: String?
    /// Turned down for this call: not offered again until the app lets the microphone go.
    private var declined: String?
    /// The recording was started from the panel, so it ends with the call.
    private var startedHere = false
    /// The user closed the panel during this recording.
    private var hiddenDuringCall = false
    private var seen: String?
    private var gone = 0
    private var polling: Task<Void, Never>?
    private let calls: CallRecorder
    private var panel: NSPanel?

    init(calls: CallRecorder) {
        self.calls = calls
    }

    static var isEnabled: Bool {
        UserDefaults.standard.object(forKey: enabledKey) as? Bool ?? true
    }

    /// Starts watching, unless the user turned it off.
    func start() {
        #if DEBUG
        // `-StudioCallPanel Zoom` shows the panel as for a call in that app, for screenshots.
        if let app = UserDefaults.standard.string(forKey: "StudioCallPanel") {
            callApp = app
            showPanel()
            return
        }
        if UserDefaults.standard.bool(forKey: "StudioDemo") { return }
        #endif
        guard polling == nil, Self.isEnabled else { return }
        polling = Task { [weak self] in
            while !Task.isCancelled {
                self?.poll()
                try? await Task.sleep(for: .seconds(3))
            }
        }
    }

    func stopWatching() {
        polling?.cancel()
        polling = nil
        callApp = nil
        update()
    }

    private func poll() {
        let app = CallDetector.callApp(amongTakingInput: CallDetector.takingInput())
        if let app {
            gone = 0
            // Twice in a row, so a moment's dictation doesn't count as a call.
            if app == seen, callApp != app { callApp = app }
            seen = app
        } else {
            seen = nil
            gone += 1
            if gone >= 2 {
                if callApp != nil, startedHere, calls.state == .recording { calls.stop() }
                callApp = nil
                declined = nil
                startedHere = false
            }
        }
        update()
    }

    var offersRecording: Bool { callApp != nil && callApp != declined && !calls.isRecording }

    func record() {
        startedHere = true
        hiddenDuringCall = false
        calls.start()
        update()
    }

    func decline() {
        declined = callApp
        update()
    }

    func stopRecording() {
        calls.stop()
        startedHere = false
        if let callApp { declined = callApp }
        update()
    }

    /// Shows the panel for a call being recorded however it was started — from the menu bar, the Calls page — unless
    /// the user closed it.
    func showForRecording() {
        hiddenDuringCall = false
        update()
    }

    func hideDuringCall() {
        hiddenDuringCall = true
        update()
    }

    /// Shows the panel while there is something to offer or a recording to show; hides it otherwise.
    func update() {
        if offersRecording || (calls.isRecording && !hiddenDuringCall) { showPanel() } else { hidePanel() }
        if !calls.isRecording { hiddenDuringCall = false }
    }

    private func showPanel() {
        if panel == nil {
            let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 400, height: 120),
                                styleMask: [.nonactivatingPanel, .titled, .fullSizeContentView, .utilityWindow],
                                backing: .buffered, defer: true)
            panel.titleVisibility = .hidden
            panel.titlebarAppearsTransparent = true
            panel.isFloatingPanel = true
            panel.level = .floating
            panel.hidesOnDeactivate = false
            panel.becomesKeyOnlyIfNeeded = true
            panel.isMovableByWindowBackground = true
            panel.isReleasedWhenClosed = false
            // Kept out of a shared screen: the hints are for the user alone (nimb did the same).
            panel.sharingType = .none
            #if DEBUG
            // A copy started for screenshots lets them see it.
            if UserDefaults.standard.bool(forKey: "StudioDemo") { panel.sharingType = .readOnly }
            #endif
            panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
            panel.standardWindowButton(.closeButton)?.isHidden = true
            panel.standardWindowButton(.miniaturizeButton)?.isHidden = true
            panel.standardWindowButton(.zoomButton)?.isHidden = true
            panel.title = String(localized: "Call")
            let host = NSHostingView(rootView: CallPanelView(watcher: self, calls: calls))
            host.sizingOptions = [.preferredContentSize]
            panel.contentView = host
            if let screen = NSScreen.main?.visibleFrame {
                panel.setFrameTopLeftPoint(NSPoint(x: screen.maxX - 420, y: screen.maxY - 12))
            }
            self.panel = panel
        }
        panel?.orderFrontRegardless()
    }

    private func hidePanel() {
        panel?.orderOut(nil)
    }
}

/// The panel: a call to record, or the one being recorded — its transcript to select from and the hints for it.
struct CallPanelView: View {
    let watcher: CallWatcher
    let calls: CallRecorder
    @State private var selection = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if calls.isRecording {
                recording
            } else {
                offer
            }
        }
        .padding(14)
        .frame(width: 400)
        // The title bar is see-through and empty: the header takes its place, as nimb's did.
        .ignoresSafeArea(.container, edges: .top)
    }

    @ViewBuilder private var recording: some View {
        HStack(spacing: 8) {
            Circle().fill(StudioColor.failure).frame(width: 8, height: 8)
            if let current = calls.current {
                Text(verbatim: current.title).font(.callout.weight(.medium)).lineLimit(1)
                Text(current.startedAt, style: .timer).font(.callout.monospacedDigit()).foregroundStyle(.secondary)
            } else {
                Text("Starting…").foregroundStyle(.secondary)
            }
            Spacer()
            Button { watcher.hideDuringCall() } label: { Image(systemName: "chevron.up") }
                .buttonStyle(.borderless)
                .help("Hide the panel; the call goes on recording, on the Calls page")
                .accessibilityLabel("Hide the panel")
            Button("Stop", action: watcher.stopRecording)
                .controlSize(.small)
                .disabled(calls.state != .recording)
        }
        if let meeting = calls.current {
            CallTranscriptView(lines: Array(calls.currentLines.suffix(60)), live: calls.live, showsTimes: false, selection: $selection) {
                calls.hint(about: selection, in: meeting)
            }
            .frame(height: 170)
            .background(.quaternary.opacity(0.25), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            HStack(spacing: 8) {
                Button("Hint for Selection", systemImage: "sparkles") { calls.hint(about: selection, in: meeting) }
                    .disabled(selection.isEmpty || calls.isHinting(meeting))
                Button("Last Words", systemImage: "text.bubble") { calls.hintOnLastWords() }
                    .disabled(calls.isHinting(meeting))
                    .help("The agent reads what was said last and suggests what to answer")
                Spacer()
                if calls.isHinting(meeting) { ProgressView().controlSize(.small) }
            }
            .controlSize(.small)
            let hints = calls.hints(of: meeting)
            if hints.isEmpty {
                Text("Select words above and ask: @\(calls.agent.id) explains them or gives an answer to say.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                // The newest three: older ones stay on the Calls page. Not in a scroll view, which a panel sized to
                // its content would squeeze to nothing.
                ForEach(hints.prefix(3)) { hint in
                    HintCard(hint: hint).fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    @ViewBuilder private var offer: some View {
        HStack(spacing: 10) {
            Image(systemName: "phone.and.waveform.fill")
                .font(.title2)
                .foregroundStyle(StudioColor.accent)
            VStack(alignment: .leading, spacing: 2) {
                Text("A call in \(watcher.callApp ?? "")").font(.callout.weight(.medium))
                Text("Transcribe it on this Mac, with hints from @\(calls.agent.id)?").font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
        }
        HStack {
            Spacer()
            Button("Not Now", action: watcher.decline)
            Button("Record", action: watcher.record)
                .buttonStyle(.borderedProminent)
                .tint(StudioColor.failure)
        }
        .controlSize(.small)
    }
}
