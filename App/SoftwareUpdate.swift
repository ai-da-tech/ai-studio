import AppKit
import Observation
import Secrets
import StudioArt
import SwiftUI
import Updates

/// AI Studio's updates from its GitHub releases: looked for once a day and from the menu, downloaded and checked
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

    private(set) var state = State.idle
    static let automaticKey = "updates.automatic"
    private static let lastCheckKey = "updates.lastCheck"

    static var current: AppVersion? {
        (Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String).flatMap(AppVersion.init)
    }

    private var updater: AppUpdater {
        // The repository is private until it goes public: the GitHub token from Settings reads its releases.
        AppUpdater(token: (try? KeychainVault().read("github-token")) ?? nil)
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
        state = .installing(release)
        do {
            let installed = Bundle.main.bundleURL
            // Before downloading: a copy that can't be replaced says so rather than quitting for nothing.
            try AppUpdater.checkReplaceable(installed)
            let app = try await updater.download(release, matching: installed)
            try AppUpdater.install(app, replacing: installed, after: ProcessInfo.processInfo.processIdentifier)
            NSApp.terminate(nil)
        } catch {
            state = .failed(error.localizedDescription)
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
            HStack {
                if case .available(let release) = update.state, let page = release.page {
                    Link("Release Page", destination: page)
                }
                Spacer()
                switch update.state {
                case .checking, .installing:
                    ProgressView().controlSize(.small)
                case .available(let release):
                    Button("Install and Reopen") { Task { await update.install(release) } }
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
        case .upToDate: String(localized: "AI Studio is up to date")
        case .available(let release): String(localized: "AI Studio \(release.version.description) is out")
        case .installing(let release): String(localized: "Installing AI Studio \(release.version.description)…")
        case .failed: String(localized: "Couldn’t look for updates")
        }
    }
}
