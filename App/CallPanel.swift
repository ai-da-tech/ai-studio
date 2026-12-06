import AppKit
import Calls
import Observation
import StudioArt
import SwiftUI

/// Watches for calls: when an app that makes calls takes the microphone, a small panel offers to record it; a call
/// recorded that way stops by itself once the app lets the microphone go. During a recording the panel shows the
/// hints. It floats over the other apps without taking the keyboard from them.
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

    /// Starts watching, when calls are shown and the user hasn't turned it off.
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
        guard polling == nil, SidebarItem.showsCalls, Self.isEnabled else { return }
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

    /// Shows the panel while there is something to offer or a recording to show; hides it otherwise.
    func update() {
        if offersRecording || (calls.isRecording && (startedHere || callApp != nil)) { showPanel() } else { hidePanel() }
    }

    private func showPanel() {
        if panel == nil {
            let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 340, height: 120),
                                styleMask: [.nonactivatingPanel, .titled, .fullSizeContentView, .utilityWindow],
                                backing: .buffered, defer: true)
            panel.titleVisibility = .hidden
            panel.titlebarAppearsTransparent = true
            panel.isFloatingPanel = true
            panel.level = .floating
            panel.hidesOnDeactivate = false
            panel.becomesKeyOnlyIfNeeded = true
            panel.isMovableByWindowBackground = true
            panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
            panel.standardWindowButton(.closeButton)?.isHidden = true
            panel.standardWindowButton(.miniaturizeButton)?.isHidden = true
            panel.standardWindowButton(.zoomButton)?.isHidden = true
            panel.title = String(localized: "Call")
            let host = NSHostingView(rootView: CallPanelView(watcher: self, calls: calls))
            host.sizingOptions = [.preferredContentSize]
            panel.contentView = host
            if let screen = NSScreen.main?.visibleFrame {
                panel.setFrameTopLeftPoint(NSPoint(x: screen.maxX - 360, y: screen.maxY - 12))
            }
            self.panel = panel
        }
        panel?.orderFrontRegardless()
    }

    private func hidePanel() {
        panel?.orderOut(nil)
    }
}

/// The panel: a call to record, or the one being recorded with the hints for it.
struct CallPanelView: View {
    let watcher: CallWatcher
    let calls: CallRecorder

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if calls.isRecording {
                HStack(spacing: 8) {
                    Circle().fill(StudioColor.failure).frame(width: 8, height: 8)
                    if let current = calls.current {
                        Text(verbatim: current.title).font(.callout.weight(.medium)).lineLimit(1)
                        Text(current.startedAt, style: .timer).font(.callout.monospacedDigit()).foregroundStyle(.secondary)
                    } else {
                        Text("Starting…").foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button("Stop", action: watcher.stopRecording)
                        .controlSize(.small)
                        .disabled(calls.state != .recording)
                }
                CallHintsView(calls: calls)
            } else {
                HStack(spacing: 10) {
                    Image(systemName: "phone.and.waveform.fill")
                        .font(.title2)
                        .foregroundStyle(StudioColor.accent)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("A call in \(watcher.callApp ?? "")").font(.callout.weight(.medium))
                        Text("Transcribe it on this Mac?").font(.caption).foregroundStyle(.secondary)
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
        .padding(14)
        .frame(width: 340)
    }
}
