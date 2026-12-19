import AppKit
import Observation
import Secrets
import StudioArt
import SwiftUI
import Updates

/// AI Studio's updates, and AI Studio Code's, from their GitHub releases (one release carries both apps): looked for once a day and from the menu, downloaded and checked
/// (the release's SHA-256, and a signature like this copy's) before anything is replaced; installed only when
/// the user says so, then AI Studio reopens.
@MainActor
@Observable
final class SoftwareUpdate {
    enum State: Equatable {
        case idle
        case checking
        case upToDate
        case available(AppRelease)
        case installing(AppRelease)
        case failed(String)
    }

    /// The app's one updater, for its window, its menu item and Settings.
    static let shared = SoftwareUpdate()

    private(set) var state = State.idle
    /// Where an install is, while it runs.
    private(set) var step: UpdateStep?
    static let automaticKey = "updates.automatic"
    private static let lastCheckKey = "updates.lastCheck"

    /// This app's name, as its updates are spoken of: AIStudio or AIStudio Code.
    static var appName: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String ?? "AIStudio"
    }

    /// The product's name as texts write it: AI Studio or AI Studio Code.
    nonisolated static var shownName: String {
        #if EDITOR_ONLY
        "AI Studio Code"
        #else
        "AI Studio"
        #endif
    }

    static var current: AppVersion? {
        (Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String).flatMap(AppVersion.init)
    }

    private var updater: AppUpdater {
        #if EDITOR_ONLY
        // The editor reads the public releases without a token: AI Studio's Keychain items would ask for access.
        // Its releases are its own repository's, ai-da-tech/editor, from 0.1.0 on.
        AppUpdater(repository: "ai-da-tech/editor", product: "AIStudioCode", token: nil)
        #else
        // The GitHub token from Settings, where there is one, reads the releases past the anonymous rate limit.
        AppUpdater(token: (try? KeychainVault().read("github-token")) ?? nil)
        #endif
    }

    /// Once a day at most, when the user hasn't turned it off; quietly unless there is an update.
    func checkInBackground() {
        let defaults = UserDefaults.standard
        guard defaults.object(forKey: Self.automaticKey) as? Bool ?? true else { return }
        #if DEBUG
        // Builds from source update from source.
        return
        #else
        if let last = defaults.object(forKey: Self.lastCheckKey) as? Date, Date.now.timeIntervalSince(last) < 24 * 3600 { return }
        Task { await check(quietly: true) }
        #endif
    }

    func check(quietly: Bool = false) async {
        guard state != .checking, let current = Self.current else { return }
        if case .installing = state { return }
        state = .checking
        do {
            let release = try await updater.newer(than: current)
            UserDefaults.standard.set(Date.now, forKey: Self.lastCheckKey)
            state = release.map(State.available) ?? .upToDate
        } catch {
            state = quietly ? .idle : .failed(error.localizedDescription)
        }
    }

    /// Downloads and checks the release, then quits; a script swaps the app and opens the new one.
    func install(_ release: AppRelease) async {
        guard state == .available(release) else { return }
        state = .installing(release)
        step = nil
        do {
            let installed = Bundle.main.bundleURL
            // Before downloading: a copy that can't be replaced says so rather than quitting for nothing.
            try AppUpdater.checkReplaceable(installed)
            let app = try await updater.download(release, matching: installed, fetch: urlSessionProgressTransport) { step in
                Task { @MainActor in self.show(step) }
            }
            let failure = String(localized: "The update failed.")
            _ = try await Task.detached {
                try AppUpdater.install(app, replacing: installed, after: ProcessInfo.processInfo.processIdentifier,
                                       failureMessage: failure)
            }.value
            show(.restarting)
            // From the run loop, not from this task: quitting waits for AI Studio to stop its sandboxes and
            // containers, and that work runs on the main actor — which this task held while AppKit waited inside
            // terminate, so neither ever went on and the update hung at "Checking the signature" (2026-12-15).
            RunLoop.main.perform(inModes: [.common]) {
                MainActor.assumeIsolated { NSApp.terminate(nil) }
            }
        } catch {
            step = nil
            state = .failed(error.localizedDescription)
        }
    }
}

extension SoftwareUpdate {
    /// Downloads report many times a second: the bar moves by half a percent at least, the bytes by half a
    /// megabyte, and a late download report doesn't step back over a check already shown.
    fileprivate func show(_ step: UpdateStep) {
        if case .downloading(let received, _) = step, let current = self.step {
            guard case .downloading(let shown, _) = current else { return }
            if let new = step.fraction, let old = current.fraction, new < 1, new - old < 0.005 { return }
            if step.fraction == nil, received - shown < 512 * 1024 { return }
        }
        self.step = step
    }
}

extension UpdateStep {
    var isDownloading: Bool { if case .downloading = self { true } else { false } }

    var fraction: Double? {
        guard case .downloading(let received, let total?) = self, total > 0 else { return nil }
        return min(1, Double(received) / Double(total))
    }

    var title: String {
        switch self {
        case .downloading(let received, let total):
            let got = ByteCountFormatter.string(fromByteCount: received, countStyle: .file)
            return total.map { String(localized: "Downloading: \(got) of \(ByteCountFormatter.string(fromByteCount: $0, countStyle: .file))") }
                ?? String(localized: "Downloading: \(got)")
        case .checkingChecksum: return String(localized: "Checking the download against the release’s checksum…")
        case .unpacking: return String(localized: "Unpacking…")
        case .checkingSignature: return String(localized: "Checking the signature; then \(SoftwareUpdate.shownName) quits and reopens…")
        case .restarting: return String(localized: "Quitting to put the new version in place; \(SoftwareUpdate.shownName) reopens by itself…")
        }
    }
}

/// The install's progress: a bar while the archive comes, then each check by name.
private struct UpdateProgressRow: View {
    let step: UpdateStep?

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            if let fraction = step?.fraction {
                ProgressView(value: fraction)
            } else {
                ProgressView().progressViewStyle(.linear)
            }
            Text(step?.title ?? String(localized: "Starting the download…"))
                .font(.caption)
                .foregroundStyle(.secondary)
                .monospacedDigit()
        }
    }
}

/// The Software Update window: what is new and the button that installs it.
struct SoftwareUpdateView: View {
    let update: SoftwareUpdate

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 14) {
                Image(nsImage: NSApp.applicationIconImage)
                    .resizable()
                    .frame(width: 56, height: 56)
                VStack(alignment: .leading, spacing: 4) {
                    Text(headline).font(.title3.weight(.semibold))
                    Text("This copy: \(SoftwareUpdate.current?.description ?? "—")")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
            }
            switch update.state {
            case .available(let release), .installing(let release):
                ScrollView {
                    Text(release.notes.isEmpty ? String(localized: "No notes for this release.") : release.notes)
                        .font(.callout)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(maxHeight: .infinity)
                .padding(10)
                .background(.quaternary.opacity(0.3), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            case .failed(let message):
                Text(verbatim: message)
                    .font(.callout)
                    .foregroundStyle(StudioColor.failure)
                    .textSelection(.enabled)
                Spacer()
            default:
                Spacer()
            }
            if case .installing = update.state {
                UpdateProgressRow(step: update.step)
            }
            HStack {
                if case .available(let release) = update.state, let page = release.page {
                    Link("Release Page", destination: page)
                }
                Spacer()
                switch update.state {
                case .checking:
                    ProgressView().controlSize(.small)
                case .installing:
                    EmptyView()
                case .available(let release):
                    Button("Install and Reopen") { Task { await update.install(release) } }
                        .buttonStyle(.glassProminent)
                        .keyboardShortcut(.defaultAction)
                default:
                    Button("Check Again") { Task { await update.check() } }
                }
            }
        }
        .padding(20)
        .frame(width: 480, height: 360)
        .task { if update.state == .idle { await update.check() } }
    }

    private var headline: String {
        switch update.state {
        case .idle, .checking: String(localized: "Looking for updates…")
        case .upToDate: String(localized: "\(SoftwareUpdate.appName) is up to date")
        case .available(let release): String(localized: "\(SoftwareUpdate.appName) \(release.version.description) is out")
        case .installing(let release): String(localized: "Installing \(SoftwareUpdate.appName) \(release.version.description)…")
        case .failed: String(localized: "Couldn’t look for updates")
        }
    }
}

/// "Check for Updates…" in the app menu: opens the Software Update window, which looks.
struct CheckForUpdatesButton: View {
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Button("Check for Updates…") {
            openWindow(id: "updates")
            NSApp.activate()
        }
    }
}
