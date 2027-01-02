import BuiltinTools
import Environments
import SwiftUI
import Terminals

struct InspectionTools: View {
    @State private var showing = false

    var body: some View {
        Button("SDKs and tools…") { showing = true }
            .sheet(isPresented: $showing) { InspectionToolsSheet() }
    }
}

private struct InspectionToolsSheet: View {
    @Environment(\.dismiss) private var dismiss
    @State private var sdk = InspectionSDK()
    @State private var session: TerminalSession?
    @State private var checking = false
    @State private var failed = false
    @State private var package: String?

    @State private var active: DeveloperSDK?
    @State private var job: Task<Void, Never>?
    @State private var message: String?
    @State private var accepted = false
    @State private var installed = Set(DeveloperSDK.allCases.filter { $0.installed })

    private func refresh() {
        sdk = InspectionSDK()
        installed = Set(DeveloperSDK.allCases.filter { $0.installed })
    }

    private func install(_ tool: DeveloperSDK) {
        active = tool
        message = nil
        job = Task {
            defer { active = nil; job = nil; refresh() }
            do {
                if let file = try await tool.prepare() {
                    try Task.checkCancellation()
                    _ = try await NSWorkspace.shared.open(file, configuration: NSWorkspace.OpenConfiguration())
                    message = String(localized: "Complete installation in macOS Installer, then check again.")
                }
            } catch {
                if !Task.isCancelled { message = error.localizedDescription }
            }
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("SDKs and tools").font(.title2.bold())
            if let session {
                TerminalPane(session: session).frame(width: 640, height: 330)
                if !session.isRunning {
                    Button("Check again") {
                        self.session = nil
                        sdk = InspectionSDK()
                        package = nil
                    }
                }
            } else {
                Text("Optional downloads. Signed packages open in macOS Installer. Android tools go into your SDK folder.")
                    .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                ForEach(DeveloperSDK.allCases, id: \.self) { tool in
                    HStack {
                        Text(verbatim: tool.rawValue)
                        Spacer()
                        if installed.contains(tool) {
                            Label("Installed", systemImage: "checkmark.circle").foregroundStyle(.secondary)
                        } else if active == tool {
                            ProgressView().controlSize(.small)
                            Button("Cancel") { job?.cancel() }
                        } else {
                            Button("Install") { install(tool) }
                                .disabled(checking || active != nil || (tool == .android && !accepted))
                        }
                    }
                }
                if !installed.contains(.android) {
                    Toggle("I accept the Android SDK license agreement", isOn: $accepted)
                    Link("Read the Android SDK license", destination: URL(string: "https://developer.android.com/studio#terms-and-conditions")!)
                }
                if let message { Text(verbatim: message).textSelection(.enabled).foregroundStyle(.secondary) }
                Divider()
                Group {
                    Text(verbatim: "Android SDK Build Tools").bold()
                    if sdk.installed {
                        Label("Installed", systemImage: "checkmark.circle")
                    } else if let manager = sdk.manager, installed.contains(.jdk) {
                        Text(verbatim: manager.path).textSelection(.enabled)
                        if let package {
                            Text(verbatim: package)
                            Text("Installs into your Android SDK. Review any license prompts in the terminal.")
                            Button("Install") {
                                session = TerminalSession(name: package, launch: ProcessLaunch(executable: manager.path,
                                    arguments: ["--sdk_root=" + manager.root, package], environment: InspectionSDK.javaEnvironment))
                            }
                        } else {
                            Button("Check available versions") {
                                checking = true
                                failed = false
                                Task {
                                    defer { checking = false }
                                    do { package = try await sdk.latestBuildTools() }
                                    catch { failed = true }
                                }
                            }.disabled(checking)
                            if checking { ProgressView().controlSize(.small) }
                            if failed { Text("Couldn’t list SDK packages. Check Java and your network connection.") }
                        }
                    } else {
                        Text("Build Tools require a JDK and Android SDK Command-line Tools.")
                    }
                    Divider()
                    Button("Request Apple Command Line Tools…") {
                        session = TerminalSession(name: "xcode-select",
                            launch: ProcessLaunch(executable: "/usr/bin/xcode-select", arguments: ["--install"]))
                    }
                }.disabled(active != nil)
            }
            HStack {
                if session == nil {
                    Button("Check again") { refresh(); message = nil; package = nil }
                        .disabled(active != nil || checking)
                }
                Spacer()
                Button("Close") { dismiss() }.disabled(session?.isRunning == true || checking || active != nil)
            }
        }
        .padding(22).frame(minWidth: 480, maxWidth: 700)
        .onDisappear { job?.cancel(); session?.close() }
    }
}
