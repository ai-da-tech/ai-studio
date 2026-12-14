import Containers
import SwiftUI

/// Containers → AI Studio's Engine: AI Studio's own Docker Engine — Docker's dockerd in a Linux machine of Lima's on Apple's
/// virtualization — instead of Docker Desktop, and the `docker` command in Terminal pointed at it.
struct DockerSettings: View {
    @State private var service = ContainerService.shared
    @State private var resources = ContainerService.shared.resources
    @State private var startsWithStudio = ContainerService.shared.startsWithStudio
    @State private var stopsOnQuit = ContainerService.shared.stopsOnQuit
    @State private var confirmsRemoval = false

    var body: some View {
        Form {
            Section {
                LabeledContent("Engine") {
                    HStack(spacing: 10) {
                        status
                        if service.activity == nil {
                            switch service.state {
                            case .running:
                                Button("Stop") { Task { await service.stop() } }
                            case .stopped, .notCreated, .notInstalled, .failed:
                                Button(service.state == .notCreated || service.state == .notInstalled ? "Set Up" : "Start") { Task { await service.start() } }
                            }
                        } else {
                            ProgressView().controlSize(.small)
                        }
                    }
                }
                if let work = service.work {
                    WorkProgressView(log: work)
                } else if let problem = service.problem {
                    Text(verbatim: problem).foregroundStyle(.red).textSelection(.enabled)
                }
                Toggle("Start when AI Studio opens", isOn: $startsWithStudio)
                    .onChange(of: startsWithStudio) { service.startsWithStudio = startsWithStudio }
                Toggle("Stop when AI Studio quits", isOn: $stopsOnQuit)
                    .onChange(of: stopsOnQuit) { service.stopsOnQuit = stopsOnQuit }
            } header: {
                // Whose it is, in every header: "Docker Engine" alone read as Colima's (the user, 2026-12-13).
                Text("AI Studio’s Docker Engine")
            } footer: {
                Text("Docker’s own engine in a Linux machine on Apple’s virtualization, with Rosetta for amd64 images and your home folder shared — no Docker Desktop needed. The first setup downloads Ubuntu and Docker, a few minutes. Stopped with AI Studio, the machine gives back its memory; its containers stop with it and their images and volumes stay.")
            }
            Section {
                Stepper("Processors: \(resources.cpus)", value: $resources.cpus, in: 1...ProcessInfo.processInfo.activeProcessorCount)
                Stepper("Memory: \(resources.memoryGiB) GB", value: $resources.memoryGiB, in: 2...max(4, Int(ProcessInfo.processInfo.physicalMemory / 1_073_741_824) - 2))
                Stepper("Disk: \(resources.diskGiB) GB", value: $resources.diskGiB, in: 20...1000, step: 20)
            } header: {
                Text("AI Studio’s Engine · Machine")
            } footer: {
                Text("Used when the machine is made; to change a machine that exists, remove it and set it up again. The disk takes only what is written on it.")
            }
            .onChange(of: resources) { service.resources = resources }
            Section {
                LabeledContent("docker in Terminal") {
                    HStack(spacing: 10) {
                        switch service.usedInTerminal {
                        case true?: Text("Uses this engine").foregroundStyle(.green)
                        case false?: Text("Uses another engine").foregroundStyle(.secondary)
                        case nil: Text(DockerCommand.executable == nil ? "Not installed" : "Unknown").foregroundStyle(.secondary)
                        }
                        if service.usedInTerminal != true, DockerCommand.executable != nil {
                            Button("Use This Engine") { Task { await service.useInTerminal() } }
                        }
                    }
                }
                ReleaseToolRow(label: "Lima", updates: ToolUpdates.lima, removeTitle: "Remove Lima")
                ReleaseToolRow(label: "Compose", updates: ToolUpdates.compose, removeTitle: "Remove Compose")
                ReleaseToolRow(label: "Buildx", updates: ToolUpdates.buildx, removeTitle: "Remove Buildx")
            } header: {
                Text("AI Studio’s Engine · docker Command")
            } footer: {
                Text("“Use This Engine” makes a docker context “ai-studio” and chooses it, so docker, docker compose and every tool that speaks Docker’s API work with this engine; compose and buildx join the docker command where it has none. Lima, Compose and Buildx come from their GitHub releases, checked against their SHA-256.")
            }
            IntelEngineSection()
            Section {
                Button("Remove the Machine…", role: .destructive) { confirmsRemoval = true }
                    .disabled(service.activity != nil || service.state == .notCreated || service.state == .notInstalled)
            } footer: {
                Text("Its containers, images and volumes go with it.")
            }
        }
        .formStyle(.grouped)
        .task {
            while !Task.isCancelled {
                await service.refresh()
                try? await Task.sleep(for: .seconds(5))
            }
        }
        .confirmationDialog("Remove the Docker machine?", isPresented: $confirmsRemoval) {
            Button("Remove", role: .destructive) { Task { await service.remove() } }
        } message: {
            Text("Every container, image and volume in it is deleted.")
        }
    }

    @ViewBuilder private var status: some View {
        if let activity = service.activity {
            Text(verbatim: activity).foregroundStyle(.secondary)
        } else {
            switch service.state {
            case .running: Text("Running").foregroundStyle(.green)
            case .stopped: Text("Stopped").foregroundStyle(.secondary)
            case .notCreated: Text("Not set up").foregroundStyle(.secondary)
            case .notInstalled: Text("Lima isn’t installed").foregroundStyle(.secondary)
            case .failed(let message): Text(verbatim: message).foregroundStyle(.red)
            }
        }
    }
}

/// The x86_64 machine QEMU emulates: set up, start, stop and remove it, and the memory and processors it gets.
private struct IntelEngineSection: View {
    @State private var service = ContainerService.intel
    @State private var resources = ContainerService.intel.resources
    @State private var stopsOnQuit = ContainerService.intel.stopsOnQuit
    @State private var confirmsRemoval = false

    var body: some View {
        Section {
            LabeledContent("x86_64 engine") {
                HStack(spacing: 10) {
                    if let activity = service.activity {
                        Text(verbatim: activity).foregroundStyle(.secondary)
                        ProgressView().controlSize(.small)
                    } else {
                        switch service.state {
                        case .running:
                            Text("Running").foregroundStyle(.green)
                            Button("Stop") { Task { await service.stop() } }
                        case .stopped:
                            Text("Stopped").foregroundStyle(.secondary)
                            Button("Start") { Task { await service.start() } }
                        case .notCreated, .notInstalled:
                            Text(LimaDockerEngine.qemu == nil ? "QEMU isn’t installed" : "Not set up").foregroundStyle(.secondary)
                            Button("Set Up") { Task { await service.start() } }
                        case .failed(let message):
                            Text(verbatim: message).foregroundStyle(.red)
                            Button("Start") { Task { await service.start() } }
                        }
                    }
                }
            }
            if let work = service.work {
                WorkProgressView(log: work)
            } else if let problem = service.problem {
                Text(verbatim: problem).foregroundStyle(.red).textSelection(.enabled)
            }
            Stepper("Processors: \(resources.cpus)", value: $resources.cpus, in: 1...ProcessInfo.processInfo.activeProcessorCount)
            Stepper("Memory: \(resources.memoryGiB) GB", value: $resources.memoryGiB, in: 2...max(4, Int(ProcessInfo.processInfo.physicalMemory / 1_073_741_824) - 2))
            Toggle("Stop when AI Studio quits", isOn: $stopsOnQuit)
                .onChange(of: stopsOnQuit) { service.stopsOnQuit = stopsOnQuit }
            if service.state == .stopped || service.state == .running {
                Button("Remove the x86_64 Machine…", role: .destructive) { confirmsRemoval = true }
                    .disabled(service.activity != nil)
            }
        } header: {
            Text("AI Studio’s x86_64 Engine · QEMU")
        } footer: {
            Text("A whole Intel machine QEMU emulates, with Docker in it: many times slower than the engine above, for amd64 programs to debug — under Rosetta the debugger can’t stop them. Setting it up installs QEMU from Homebrew if it isn’t here. Pick it as a container configuration’s engine, or in Containers.")
        }
        .onChange(of: resources) { service.resources = resources }
        .task {
            while !Task.isCancelled {
                await service.refresh()
                try? await Task.sleep(for: .seconds(5))
            }
        }
        .confirmationDialog("Remove the x86_64 machine?", isPresented: $confirmsRemoval) {
            Button("Remove", role: .destructive) { Task { await service.remove() } }
        } message: {
            Text("Every container, image and volume in it is deleted.")
        }
    }
}
