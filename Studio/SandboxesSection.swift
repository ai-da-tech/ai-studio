import Environments
import Store
import StudioArt
import SwiftUI

/// What the Sandboxes page shows: Docker Sandboxes, or what new ones are made with, which was Settings → Sandboxes
/// (the user, 2026-12-13: Setup and Settings mustn't both have them). Apple's containers went (the user, 2026-12-16:
/// they are containers, not sandboxes); a stored "apple" reads as the default.
enum SandboxKind: String, CaseIterable {
    case docker, defaults
    static let key = "sandboxes.kind"
}

/// The Sandboxes page: Docker Sandboxes or their defaults, as picked at its top.
struct SandboxesSection: View {
    let projects: ProjectList
    @AppStorage(SandboxKind.key) private var kind = SandboxKind.docker

    var body: some View {
        VStack(spacing: 0) {
            SandboxKindPicker()
            Rectangle().fill(StudioColor.hairline).frame(height: 1)
            switch kind {
            case .docker: SandboxesPage(projects: projects)
            case .defaults:
                SectionPage(title: "Sandboxes", subtitle: "What new sandboxes are made with") {
                    SandboxSettings()
                }
            }
        }
    }
}

/// The page's tabs, in a strip under the window's line at the left, where Providers, Local Models and Containers have
/// theirs: they stood in the window's line at its right end, cut by the window's edge (the check of 2026-12-14).
struct SandboxKindPicker: View {
    @AppStorage(SandboxKind.key) private var kind = SandboxKind.docker

    var body: some View {
        HStack(spacing: 10) {
            Picker("Sandboxes", selection: $kind) {
                Text("Docker Sandboxes").tag(SandboxKind.docker)
                // Named for what it is: what new ones are made with, not "Defaults" of nothing said (the user, 2026-12-13).
                Text("For New Sandboxes").tag(SandboxKind.defaults)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .fixedSize()
            Spacer()
        }
        .font(.callout)
        .controlSize(.small)
        .padding(.horizontal, 12)
        .frame(height: 40)
        .studioGlassBar()
    }
}
