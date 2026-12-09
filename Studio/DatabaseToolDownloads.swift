import AppKit
import Databases
import StudioArt
import SwiftUI

/// The databases' programs AI Studio downloads when one is missing: it asks first, shows what it fetches at the foot
/// of the Databases page, and goes on with what the user wanted once it's there.
@MainActor
@Observable
final class DatabaseToolDownloads {
    static let shared = DatabaseToolDownloads()

    /// What is being fetched now, by package: the formula or program in progress.
    private(set) var running: [DatabaseToolPackage: String] = [:]

    /// Asks whether to download the package that has `program`; downloads it and then does `then`.
    func offer(_ package: DatabaseToolPackage, for program: String, then: @escaping @MainActor () -> Void) {
        guard running[package] == nil else { return }
        let alert = NSAlert()
        alert.messageText = String(localized: "\(program) isn't on this Mac")
        alert.informativeText = String(localized: "AI Studio can download \(package.title) (\(package.programs.joined(separator: ", ")); about \(package.approximateMegabytes) MB) into its own folder, checked against their SHA-256, and go on.")
        alert.addButton(withTitle: String(localized: "Download"))
        alert.addButton(withTitle: String(localized: "Cancel"))
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        install(package, then: then)
    }

    func install(_ package: DatabaseToolPackage, then: @escaping @MainActor () -> Void = {}) {
        guard running[package] == nil else { return }
        running[package] = package.title
        Task {
            do {
                try await package.install { step in Task { @MainActor in DatabaseToolDownloads.shared.running[package] = step } }
                running[package] = nil
                then()
            } catch {
                running[package] = nil
                let alert = NSAlert()
                alert.messageText = String(localized: "\(package.title) couldn't be downloaded")
                alert.informativeText = error.localizedDescription
                alert.runModal()
            }
        }
    }
}

/// What is being downloaded, at the foot of the page.
struct DatabaseToolDownloadBanner: View {
    let downloads = DatabaseToolDownloads.shared

    var body: some View {
        if !downloads.running.isEmpty {
            VStack(alignment: .leading, spacing: 4) {
                ForEach(Array(downloads.running.keys).sorted { $0.rawValue < $1.rawValue }) { package in
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text("Downloading \(package.title)…")
                        if let step = downloads.running[package], step != package.title {
                            Text(verbatim: step).foregroundStyle(.secondary)
                        }
                    }
                }
            }
            .font(.callout)
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 10))
            .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(StudioColor.hairline))
            .padding(12)
            .transition(.move(edge: .bottom).combined(with: .opacity))
        }
    }
}
