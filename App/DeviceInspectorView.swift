import AppKit
import BuiltinTools
import SwiftUI
import UniformTypeIdentifiers

struct DeviceInspectorButton: View {
    let target: DeviceInspector?
    @State private var shown = false

    var body: some View {
        Group {
            if target == nil {
                DeviceButton("Connected iPhones and iPads", "iphone.gen3") { shown = true }
            } else {
                DeviceButton("Files and processes", "folder") { shown = true }
            }
        }
            .sheet(isPresented: $shown) { DeviceInspectorView(target: target) }
    }
}

struct DeviceInspectorHeader: View {
    let target: String?
    let android: Bool
    let phones: [String: String]
    @Binding var phone: String
    let canInstall: Bool
    let refreshPhones: () -> Void
    let install: () -> Void
    let dismiss: () -> Void

    var body: some View {
        HStack {
            if target == nil {
                Picker("Device", selection: $phone) {
                    Text("Select a device").tag("")
                    ForEach(phones.keys.sorted(), id: \.self) { id in
                        Text(verbatim: (phones[id] ?? id) + " · " + id.suffix(6)).tag(id)
                    }
                }
                .lineLimit(1).truncationMode(.middle)
                .help(Text(verbatim: phones[phone] ?? ""))
                DeviceButton("Refresh device list", "arrow.clockwise", action: refreshPhones)
            } else if let target {
                Text(verbatim: target).font(.headline).lineLimit(1)
                    .truncationMode(.middle).textSelection(.enabled).help(Text(verbatim: target))
            }
            Spacer()
            DeviceButton(android ? "Install APK…" : target == nil ? "Install .app or IPA…" : "Install .app…",
                         "square.and.arrow.down", action: install)
                .disabled(!canInstall)
            Button("Done") { dismiss() }.keyboardShortcut(.cancelAction)
        }
    }
}

private struct DeviceInspectorView: View {
    let target: DeviceInspector?
    @Environment(\.dismiss) private var dismiss
    @State private var phones: [String: String] = [:]
    @State private var phone = ""
    @State private var processes = false
    @State private var processFilter = ""
    @State private var resources = false
    @State private var snapshot = false
    @State private var previousProcesses = ""
    @State private var changes: [String]?
    @State private var changesOnly = false

    private var displayedOutput: String {
        guard snapshot else { return output }
        let text = changesOnly ? changes?.joined(separator: "\n") ?? output : output
        if text.isEmpty { return String(localized: "No process changes") }
        guard !processFilter.isEmpty else { return text }
        return text.split(separator: "\n").filter { $0.localizedCaseInsensitiveContains(processFilter) }
            .joined(separator: "\n")
    }
    @State private var path = ""
    @State private var bundle = ""
    @State private var output = ""
    @State private var busy = false
    @State private var pending: DeviceInspector.Operation?
    @State private var confirmation = ""

    private var device: DeviceInspector? { target ?? (phones[phone] == nil ? nil : .phone(phone)) }
    private var android: Bool { if case .android = target { true } else { false } }
    private var needsBundle: Bool { !android && bundle.isEmpty }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            DeviceInspectorHeader(target: target?.identifier, android: android, phones: phones, phone: $phone,
                                  canInstall: device != nil, refreshPhones: refreshPhones,
                                  install: { choose(install: true) }, dismiss: { dismiss() })
            Picker("View", selection: $processes) {
                Text("Files").tag(false)
                Text("Processes").tag(true)
            }.pickerStyle(.segmented)
            if processes {
                HStack {
                    TextField("Filter processes by name or PID", text: $processFilter)
                    if !android {
                        Toggle("Changes only", isOn: $changesOnly).disabled(changes == nil || !snapshot)
                    }
                    if android {
                        Toggle("CPU and memory", isOn: $resources)
                            .onChange(of: resources) { run(.processes) }
                    }
                }
            } else {
                if !android { TextField("App bundle ID", text: $bundle) }
                TextField("Device path", text: $path).onSubmit { if !needsBundle { run(.files) } }
                Text("Enter a folder to list or upload, or a full file path to download.").font(.caption)
            }
            HStack {
                DeviceButton(processes ? "Refresh processes" : "Refresh files", "arrow.clockwise") {
                    run(processes ? .processes : .files)
                }.disabled(!processes && needsBundle)
                if !processes {
                    DeviceButton("Upload…", "arrow.up.doc") { choose(install: false) }.disabled(needsBundle)
                    DeviceButton("Download…", "arrow.down.doc") { download() }.disabled(needsBundle || path.split(separator: "/").isEmpty)
                }
                if target == nil {
                    DeviceButton("Connection and lock status", "lock.iphone") {
                        guard let device else { return }
                        busy = true
                        snapshot = false
                        output = ""
                        Task {
                            defer { busy = false }
                            do { output = try await device.phoneDiagnostics() }
                            catch { output = error.localizedDescription }
                        }
                    }
                }
                if busy { ProgressView().controlSize(.small) }
            }.disabled(device == nil)
            ScrollView([.vertical, .horizontal]) {
                if target == nil && phones.isEmpty && !busy && output.isEmpty {
                    ContentUnavailableView("No devices available.", systemImage: "iphone.gen3",
                                           description: Text("Connect an iPhone or iPad, unlock it, then refresh."))
                } else {
                    Text(verbatim: displayedOutput).font(.system(.body, design: .monospaced)).textSelection(.enabled)
                }
            }.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
        .padding().frame(minWidth: 620, minHeight: 420)
        .disabled(busy).interactiveDismissDisabled(busy)
        .onAppear { if android { path = "/sdcard/Download" }; if target == nil { refreshPhones() } }
        .onChange(of: phone) {
            previousProcesses = ""
            changes = nil
            changesOnly = false
            processFilter = ""
            output = ""
            bundle = ""
            path = ""
            if processes && device != nil { run(.processes) }
        }
        .onChange(of: processes) { output = ""; snapshot = false; if processes { run(.processes) } }
        .onChange(of: bundle) { output = "" }
        .onChange(of: path) { output = "" }
        .confirmationDialog("Confirm device change", isPresented: Binding(get: { pending != nil }, set: { if !$0 { pending = nil } })) {
            Button("Continue") { if let pending { run(pending) } }
        } message: { Text(verbatim: confirmation) }
    }

    private func refreshPhones() {
        busy = true
        Task {
            defer { busy = false }
            do {
                phones = try await DeviceInspector.phones()
                if phones[phone] == nil {
                    phone = ""
                    output = ""
                }
            } catch { output = error.localizedDescription }
        }
    }

    private func choose(install: Bool) {
        guard let device else { return }
        let panel = NSOpenPanel()
        if install {
            panel.allowedContentTypes = android ? [UTType(filenameExtension: "apk") ?? .data] : [.applicationBundle]
            if target == nil, let ipa = UTType(filenameExtension: "ipa") { panel.allowedContentTypes.append(ipa) }
        }
        guard panel.runModal() == .OK, let file = panel.url else { return }
        confirmation = [file.path, "→ " + device.identifier, install ? "" : bundle + " / " + path,
                        String(localized: "An existing file or app may be replaced.")].joined(separator: "\n")
        pending = install ? .install(file) : .upload(file)
    }

    private func download() {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = URL(fileURLWithPath: path).lastPathComponent
        guard panel.runModal() == .OK, let url = panel.url else { return }
        run(.download(url))
    }

    private func run(_ action: DeviceInspector.Operation) {
        guard let device, !busy else { return }
        busy = true
        output = ""
        Task {
            defer { busy = false }
            do {
                snapshot = false
                if case .processes = action {
                    output = try await device.processSnapshot(resources: resources)
                    if !android {
                        changes = DeviceInspector.processChanges(from: previousProcesses, to: output)
                        if changes == nil { changesOnly = false }
                        previousProcesses = output
                    }
                    snapshot = true
                } else {
                    output = try await device.perform(action, bundle: bundle, path: path)
                }
                if output.isEmpty { output = String(localized: "Done") }
            } catch { output = error.localizedDescription }
        }
    }
}

private extension DeviceInspector {
    var identifier: String {
        switch self { case .android(let id), .simulator(let id), .phone(let id): id }
    }
}

@MainActor @Observable
final class DevicePreviewSettings {
    // Only the destination of an explicit move can consume this draft.
    @ObservationIgnored private var input: (id: String, text: String)?
    @ObservationIgnored private var pending: (id: String, text: String)?

    func restoreInput(for id: String) -> String {
        input = pending?.id == id ? pending : nil
        pending = nil
        return input?.text ?? ""
    }

    func updateInput(_ text: String, for id: String) {
        input = text.isEmpty ? nil : (id, text)
    }

    func prepareMove() {
        pending = input
        input = nil
    }

    func clearInput() {
        input = nil
        pending = nil
    }

    private var deviceID: String?
    var zoom = 1.0
    var turns = 0

    func select(_ id: String) {
        guard deviceID != id else { return }
        deviceID = id
        zoom = 1
        turns = 0
    }
}

struct DevicePreview<Content: View>: View {
    let image: NSImage
    let settings: DevicePreviewSettings
    let deviceID: String
    @ViewBuilder let content: () -> Content
    private var zoom: Double {
        get { settings.zoom }
        nonmutating set { settings.zoom = newValue }
    }
    private var turns: Int {
        get { settings.turns }
        nonmutating set { settings.turns = newValue }
    }
    @State private var failure: String?

    var body: some View {
        VStack(spacing: 4) {
            GeometryReader { box in
                let swapped = !turns.isMultiple(of: 2)
                let width = box.size.width * zoom
                let height = box.size.height * zoom
                ScrollView([.horizontal, .vertical]) {
                    content()
                        .frame(width: swapped ? height : width, height: swapped ? width : height)
                        .rotationEffect(.degrees(Double(turns) * 90))
                        .frame(width: width, height: height)
                }
            }
            HStack {
                DeviceButton("Zoom out", "minus.magnifyingglass") { zoom -= 0.25 }.disabled(zoom <= 1)
                Button(zoom.formatted(.percent)) { zoom = 1 }
                    .buttonStyle(.plain).monospacedDigit().help("Reset zoom")
                DeviceButton("Zoom in", "plus.magnifyingglass") { zoom += 0.25 }.disabled(zoom >= 3)
                DeviceButton("Rotate preview", "rotate.right") { turns = (turns + 1) % 4 }
                DeviceButton("Save screenshot…", "camera") { save() }
            }
            if let failure {
                Text(verbatim: failure).font(.caption).lineLimit(2).help(Text(verbatim: failure))
            }
        }
        .onChange(of: deviceID, initial: true) { settings.select(deviceID) }
    }

    private func save() {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.png]
        panel.nameFieldStringValue = "Screenshot.png"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            guard let data = image.tiffRepresentation, let png = NSBitmapImageRep(data: data)?.representation(using: .png, properties: [:])
            else { throw CocoaError(.fileWriteUnknown) }
            try png.write(to: url, options: .atomic)
            failure = nil
        } catch { failure = error.localizedDescription }
    }
}
