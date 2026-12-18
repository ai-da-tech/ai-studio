import AgentKit
import AppKit
import Observation
import SwiftUI

/// The menu bar icon while AI Studio works: its spark breathes while an agent is at work, and a dot marks tasks
/// waiting for the user. Looked at once a second; the pulse turns at 12 frames a second only while it runs.
@MainActor
@Observable
final class MenuBarPulse {
    private(set) var working = 0
    private(set) var waiting = 0
    private var animating = false
    private(set) var frame = 0
    private var loop: Task<Void, Never>?

    static let frames = 24

    /// The breathing, as frames: the spark from 70 % to full size and back, the ring a little fainter at its smallest.
    private static let pulse: [NSImage] = (0..<frames).map { index in
        let wave = (1 - cos(Double(index) / Double(frames) * 2 * .pi)) / 2
        return StudioGlyph.image(spark: 0.7 + 0.3 * wave, ring: 0.55 + 0.45 * wave)
    }
    private static let pulseWaiting: [NSImage] = (0..<frames).map { index in
        let wave = (1 - cos(Double(index) / Double(frames) * 2 * .pi)) / 2
        return StudioGlyph.image(spark: 0.7 + 0.3 * wave, ring: 0.55 + 0.45 * wave, badge: true)
    }
    private static let waitingImage = StudioGlyph.image(badge: true)

    var image: NSImage {
        if animating { return (waiting > 0 ? Self.pulseWaiting : Self.pulse)[frame % Self.frames] }
        return waiting > 0 ? Self.waitingImage : StudioGlyph.menuBar
    }

    func start(projects: ProjectList, workspaces: TaskWorkspaces) {
        guard loop == nil else { return }
        loop = Task { [weak self] in
            var polling = ActivityPolling()
            while !Task.isCancelled, let self {
                if polling.shouldSample {
                    let items = AgentActivity.families(projects: projects, workspaces: workspaces)
                    // A mixed branch appears under Waiting once, but its running work still animates.
                    let active = items.contains(where: \.running)
                    if active != animating { animating = active }
                    let working = items.filter(\.runningOnly).count
                    let waiting = items.filter(\.waiting).count
                    if working != self.working { self.working = working }
                    if waiting != self.waiting { self.waiting = waiting }
                }
                if self.animating { self.frame = (self.frame + 1) % Self.frames }
                let delay = polling.advance(working: self.animating)
                try? await Task.sleep(for: delay)
            }
        }
    }
}

/// The menu bar's icon: the pulse's frame, with what it means for VoiceOver.
struct MenuBarGlyph: View {
    let pulse: MenuBarPulse
    @Environment(\.openWindow) private var openWindow

    private var activity: Text {
        if pulse.working > 0, pulse.waiting > 0 {
            let running = String(localized: "Working now: \(pulse.working)")
            let waiting = String(localized: "Waiting for you: \(pulse.waiting)")
            return Text(verbatim: running + " · " + waiting)
        }
        if pulse.waiting > 0 { return Text("Waiting for you: \(pulse.waiting)") }
        if pulse.working > 0 { return Text("Working now: \(pulse.working)") }
        return Text("No agents running")
    }

    var body: some View {
        Image(nsImage: pulse.image)
            .accessibilityLabel(Text(verbatim: "AIStudio"))
            .accessibilityValue(activity)
            .help(activity)
            // The menu bar is there even with every window closed: a notification's click opens the main one from here.
            .onAppear { AppDelegate.current?.openWindowAction = openWindow }
    }
}
