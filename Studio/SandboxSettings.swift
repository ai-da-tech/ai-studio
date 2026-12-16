import Environments
import SwiftUI

/// Sandboxes → For New Sandboxes: the template every new Docker Sandbox is made from — processors,
/// memory, hosts it may and may not reach, environment variables — and what happens to them when AI Studio quits.
struct SandboxSettings: View {
    @State private var defaults = SandboxDefaults.current
    @State private var allowed = SandboxDefaults.current.allowedHosts.joined(separator: "\n")
    @State private var denied = SandboxDefaults.current.deniedHosts.joined(separator: "\n")
    @State private var environment = SandboxDefaults.current.environment.joined(separator: "\n")
    @AppStorage(AppDelegate.stopsSandboxesOnQuitKey) private var stopsSandboxes = true
    @AppStorage(SandboxManager.startAtLaunchKey) private var startsAtLaunch = true
    @AppStorage(IsolatedPlaces.stopsEnginesOnQuitKey) private var stopsEngines = false

    private static let macCores = ProcessInfo.processInfo.activeProcessorCount
    private static let macMemory = Int(ProcessInfo.processInfo.physicalMemory / 1_073_741_824)

    var body: some View {
        Form {
            // Whether sbx runs is on the Docker Sandboxes tab, with Start: not again here (the user, 2026-12-13). This
            // tab is only what new ones are made with.
            Section {
                // The value beside its arrows at the row's end, as every other row has it: it stood by the name, the
                // arrows a row's width away (the check of 2026-12-14).
                LabeledContent("Processors") {
                    HStack(spacing: 8) {
                        Text(defaults.cpus == 0 ? String(localized: "Automatic") : String(defaults.cpus)).monospacedDigit()
                        Stepper("Processors", value: $defaults.cpus, in: 0...Self.macCores).labelsHidden()
                    }
                }
                LabeledContent("Memory") {
                    HStack(spacing: 8) {
                        Text(defaults.memoryGiB == 0 ? String(localized: "Automatic") : "\(defaults.memoryGiB) GB").monospacedDigit()
                        Stepper("Memory", value: $defaults.memoryGiB, in: 0...max(2, Self.macMemory - 2)).labelsHidden()
                    }
                }
                Picker("Room for Docker", selection: $defaults.dockerGiB) {
                    Text("Automatic").tag(0)
                    ForEach([10, 32, 64, 128, 256], id: \.self) { size in Text(verbatim: "\(size) GB").tag(size) }
                }
            } header: {
                Text("Resources")
            } footer: {
                Text("Automatic: a sandbox gets all of this Mac’s processors and half its memory, as sbx decides. Room for Docker is the sandbox’s own Docker: its images, containers and volumes — automatically 64 GB for a project with a Dockerfile or a compose file, 10 GB for any other. It takes on this Mac only what it holds, and applies to sandboxes made after the change.")
            }
            Section {
                hostsField("Allowed hosts", text: $allowed, prompt: "api.example.com\n*.corp.example.com")
                hostsField("Blocked hosts", text: $denied, prompt: "*.ads.example\ntelemetry.example.com")
            } header: {
                Text("Network")
            } footer: {
                Text("A new Docker Sandbox reaches the internet as sbx’s global policy allows, plus these hosts; blocked hosts it never reaches, whatever else allows them. A sandbox’s own rules, and every host it reached or was refused, are on its Network tab in Docker Sandboxes.")
            }
            Section {
                hostsField("Variables", text: $environment, prompt: "TZ=Europe/Moscow\nGOFLAGS=-mod=mod")
            } header: {
                Text("Environment")
            } footer: {
                Text("KEY=VALUE, one per line, given to every new sandbox. Not for secrets: they are kept in plain settings.")
            }
            // Starting and stopping with AI Studio (the user, 2026-12-15: "a setting to start the engine when the
            // studio starts and stop it when it quits"); Start at Launch was a checkbox in Docker Sandboxes' bar.
            Section {
                Toggle("Start the engines when AI Studio opens", isOn: $startsAtLaunch)
                Toggle("Stop sandboxes when AI Studio quits", isOn: $stopsSandboxes)
                    .disabled(stopsEngines)
                Toggle("Stop the engines too", isOn: $stopsEngines)
            } header: {
                Text("With AI Studio")
            } footer: {
                Text("Opening starts sandboxd with every stopped sandbox of AI Studio. Quitting stops AI Studio’s Docker Sandboxes and sbx’s kit builder, so their virtual machines give back their memory; they keep their files and start again when a project needs them. Stopping the engines stops sandboxd as well, with everything running in it — your own sandboxes outside AI Studio too.")
            }
        }
        .formStyle(.grouped)
        .onChange(of: defaults) { save() }
        .onChange(of: allowed) { save() }
        .onChange(of: denied) { save() }
        .onChange(of: environment) { save() }
    }

    private func hostsField(_ title: LocalizedStringKey, text: Binding<String>, prompt: String) -> some View {
        LabeledContent(title) {
            TextField(title, text: text, prompt: Text(verbatim: prompt), axis: .vertical)
                .labelsHidden()
                .lineLimit(2...6)
                .font(.code())
        }
    }

    private func save() {
        var saved = defaults
        saved.allowedHosts = SandboxDefaults.lines(allowed)
        saved.deniedHosts = SandboxDefaults.lines(denied)
        saved.environment = SandboxDefaults.lines(environment.replacingOccurrences(of: ",", with: "\u{1}")).map { $0.replacingOccurrences(of: "\u{1}", with: ",") }
        SandboxDefaults.current = saved
    }
}
