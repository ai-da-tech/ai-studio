import AppKit
import BuiltinTools
import Debugging
import Running
import SwiftUI

struct DeviceButton: View {
    let title: LocalizedStringKey
    let symbol: String
    let action: () -> Void

    init(_ title: LocalizedStringKey, _ symbol: String, action: @escaping () -> Void) {
        self.title = title
        self.symbol = symbol
        self.action = action
    }

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol).font(.system(size: 13, weight: .medium))
                .frame(width: 18, height: 18)
        }
        .buttonStyle(.glass)
        .help(Text(title))
        .accessibilityLabel(Text(title))
    }
}

struct DeviceToolbar<Actions: View, Settings: View>: View {
    @Binding var selection: String
    let ids: [String]
    let titles: [String: String]
    let running: Set<String>
    var physical = false
    let details: String
    let operation: LocalizedStringKey?
    let refresh: () -> Void
    @ViewBuilder let actions: () -> Actions
    @ViewBuilder let settings: () -> Settings
    @State private var expanded = false

    private func deviceRows(_ devices: [String]) -> some View {
        ForEach(devices, id: \.self) { id in
            let label = MobileDeviceLabel.unique(titles[id] ?? id, id: id, titles: titles)
            Text(verbatim: id != selection && running.contains(id) ? "● " + label : label).tag(id)
        }
    }

    var body: some View {
        HStack(spacing: 4) {
            if let operation {
                Image(systemName: "hourglass").help(Text(operation)).accessibilityLabel(Text(operation))
            } else if !details.isEmpty {
                let active = running.contains(selection)
                let status: LocalizedStringKey = active ? (physical ? "Connected" : "Running") : "Stopped"
                Image(systemName: active ? "checkmark.circle.fill" : "stop.circle")
                    .foregroundStyle(active ? Color.green : Color.secondary)
                    .help(Text(status)).accessibilityLabel(Text(status))
            }
            Picker("Devices", selection: $selection) {
                if !ids.contains(selection) { Text("Select a device").tag(selection) }
                let online = ids.filter { running.contains($0) }
                let stopped = ids.filter { !running.contains($0) }
                deviceRows(online)
                if !online.isEmpty && !stopped.isEmpty { Divider() }
                deviceRows(stopped)
            }
            .labelsHidden().lineLimit(1).truncationMode(.middle)
            .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
            .help(Text(verbatim: details))
            actions()
            DeviceButton("Refresh", "arrow.clockwise", action: refresh)
            DeviceButton("Settings", "gearshape") { expanded.toggle() }
                .popover(isPresented: $expanded) {
                    VStack(alignment: .leading, spacing: 10) {
                        if !details.isEmpty {
                            Text(verbatim: details).font(.caption).textSelection(.enabled)
                                .fixedSize(horizontal: false, vertical: true)
                            Divider()
                        }
                        settings()
                    }.frame(width: 290).padding()
                }
        }
        .controlSize(.small)
        .buttonStyle(.glass)
        .disabled(operation != nil)
        .padding(.horizontal, 12)
        .frame(minHeight: 36)
    }
}

struct DeviceScreen<Content: View>: View {
    var symbol = "iphone"
    let selected: Bool
    let refresh: () -> Void
    let running: Bool
    let busy: Bool
    let problem: String?
    @ViewBuilder let content: () -> Content

    var body: some View {
        ZStack {
            Color.black.opacity(0.85)
            if busy {
                ProgressView().controlSize(.small)
            } else if running {
                content()
            } else if problem == nil {
                VStack(spacing: 8) {
                    Image(systemName: symbol).font(.system(size: 40))
                    if !selected {
                        Text("No devices available.")
                        DeviceButton("Refresh", "arrow.clockwise", action: refresh)
                    }
                }.foregroundStyle(.secondary)
            }
            if let problem, !busy {
                VStack(spacing: 8) {
                    ScrollView {
                        Text(verbatim: problem).font(.caption).textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }.frame(maxHeight: 100)
                    DeviceButton("Refresh", "arrow.clockwise", action: refresh)
                }
                    .padding(8)
                    .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 8)).padding(10)
                    .frame(maxHeight: .infinity, alignment: running ? .bottom : .center)
            }
        }
        .environment(\.colorScheme, .dark)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

struct DeviceInput: View {
    @Binding var text: String
    let submit: () -> Void
    let enter: () -> Void
    let home: () -> Void
    let flutter: (() -> Void)?

    var body: some View {
        HStack(spacing: 8) {
            TextField("Type into the focused field", text: $text)
                .textFieldStyle(.roundedBorder).onSubmit(submit)
            DeviceButton("Return", "return", action: enter)
            DeviceButton("Home", "house", action: home)
            if let flutter {
                DeviceButton("Use for Flutter", "target", action: flutter).foregroundStyle(Color.accentColor)
            }
        }.controlSize(.small).padding(10)
    }
}

@MainActor
final class MobileDeviceWindow: NSObject, NSWindowDelegate {
    private var window: NSWindow?
    private var onClose: (() -> Void)?
    private let frameName = "MobileDevices"

    func focus() -> Bool {
        guard let window else { return false }
        if window.isMiniaturized { window.deminiaturize(nil) }
        window.makeKeyAndOrderFront(nil)
        return true
    }

    func show(title: String, panel: MobileDevices, onClose: @escaping () -> Void) {
        guard !focus() else { return }
        let window = NSWindow(contentViewController: NSHostingController(rootView: panel))
        window.isReleasedWhenClosed = false
        window.delegate = self
        window.title = String(localized: "Mobile Devices") + " — " + title
        if !window.setFrameUsingName(frameName) {
            window.setContentSize(NSSize(width: 460, height: 760))
            window.center()
        }
        self.window = window
        self.onClose = onClose
        window.makeKeyAndOrderFront(nil)
    }

    func close() { window?.close() }

    func windowWillClose(_ notification: Notification) {
        window?.saveFrame(usingName: frameName)
        window = nil
        let closed = onClose
        onClose = nil
        closed?()
    }
}

struct MobileDevices: View {
    let debugger: ProjectDebugger
    let targets: FlutterTargets
    let local: Bool
    @Binding var android: Bool
    let detached: Bool
    let move: () -> Void
    let close: () -> Void
    @Binding var logs: Bool
    let iosPreview: DevicePreviewSettings
    let androidPreview: DevicePreviewSettings

    var body: some View {
        VStack(spacing: 8) {
            HStack(spacing: 6) {
                Picker("Mobile Devices", selection: $android) {
                    Text(verbatim: "iOS").tag(false)
                    Text(verbatim: "Android").tag(true)
                }.pickerStyle(.segmented).labelsHidden().fixedSize()
                Spacer(minLength: 0)
                if !android { DeviceInspectorButton(target: nil) }
                DeviceButton(detached ? "Return to sidebar" : "Open in separate window",
                             detached ? "sidebar.right" : "macwindow.on.rectangle", action: move)
                if !detached { DeviceButton("Close Mobile Devices", "xmark", action: close) }
            }.padding(.horizontal, 12)
            if android {
                AndroidPanel(select: select, preview: androidPreview).id(targets.panelRequest?.id)
            } else {
                SimulatorWindow(useForFlutter: select, preview: iosPreview).id(targets.panelRequest?.id)
            }
            if let chosen = targets.chosenTitle {
                Text(verbatim: "Flutter · " + chosen)
                    .font(.caption).lineLimit(1).help("Target for the next Flutter launch")
            }
            if let run = debugger.shownSession, run.isFlutterApp, run.isLive {
                Divider()
                let controls = VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text(verbatim: run.name).lineLimit(1).font(.headline)
                        Spacer()
                        if run.flutterUpdate == .pending { ProgressView().controlSize(.small) }
                        if let duration = run.flutterUpdateDuration {
                            Text(duration.formatted(.units(allowed: [.seconds, .milliseconds], width: .abbreviated)))
                                .monospacedDigit().help("Flutter update duration")
                        }
                    }
                    HStack {
                        DeviceButton("Hot Reload", "bolt.fill") { run.hotReload() }.foregroundStyle(.orange)
                        DeviceButton("Hot Restart", "arrow.counterclockwise") { run.hotRestart() }
                        DeviceButton("Restart", "arrow.clockwise.circle") { debugger.restart(run) }.disabled(run.configuration == nil)
                        DeviceButton("Inspector", "scope") { run.openDevTools() }.disabled(!run.isLocal || run.vmServiceURI == nil)
                    }.disabled(run.flutterUpdate == .pending)
                    if case .failed(let reason) = run.flutterUpdate {
                        Text(verbatim: reason).foregroundStyle(.red).lineLimit(2).help(Text(verbatim: reason))
                    }
                    DisclosureGroup("Debug Console", isExpanded: $logs) {
                        if logs {
                            ScrollView { Text(verbatim: String(run.console.text.suffix(4000))).textSelection(.enabled) }
                                .font(.system(.caption, design: .monospaced)).frame(minHeight: 44, idealHeight: 110, maxHeight: 110)
                        }
                    }
                }.padding(.horizontal)
                ViewThatFits(in: .vertical) {
                    controls.fixedSize(horizontal: false, vertical: true)
                    ScrollView { controls }.frame(minHeight: 76, maxHeight: 220)
                }
            }
        }
        .frame(maxHeight: .infinity, alignment: .top)
        .controlSize(.small).padding(.vertical, 8)
        .frame(minWidth: 400, minHeight: detached ? 440 : nil)
    }

    private func select(_ id: String) {
        targets.chosen = local ? id : FlutterMacDevice.named(id)
    }
}

private struct AndroidPanel: View {
    let select: (String) -> Void
    let preview: DevicePreviewSettings
    @State private var choices: [AndroidChoice] = []
    @AppStorage("mobile.android.device") private var selection = ""
    @State private var camera = AndroidDisplay.Camera.configured
    @State private var operation: LocalizedStringKey?
    private var busy: Bool { operation != nil }
    @State private var problem: String?
    @State private var text = ""
    @State private var submission: UUID?
    @State private var latitude = ""
    @State private var longitude = ""
    @State private var confirmStop = false
    @State private var refresh = UUID()
    private var choice: AndroidChoice? { choices.first { $0.id == selection } }
    private var device: AndroidDisplay? { choice?.online }

    var body: some View {
        VStack(spacing: 0) {
            DeviceToolbar(selection: $selection, ids: choices.map(\.id),
                          titles: Dictionary(uniqueKeysWithValues: choices.map { ($0.id, MobileDeviceLabel.android($0.name)) }),
                          running: Set(choices.filter { $0.online != nil }.map(\.id)),
                          physical: device?.virtual == false,
                          details: device.map { "\($0.name) · \($0.id)" } ?? choice?.name ?? "", operation: operation,
                          refresh: reloadDevices) {
                if let device {
                    DeviceInspectorButton(target: .android(device.id))
                    if device.virtual {
                        DeviceButton("Shut Down", "power") { confirmStop = true }.foregroundStyle(.red)
                            .confirmationDialog("Shut Down", isPresented: $confirmStop) {
                                Button("Shut Down", role: .destructive) { Task { await load(stop: device) } }
                            }
                    }
                } else {
                    DeviceButton("Start", "play.fill", action: start)
                        .foregroundStyle(.green).disabled(choice == nil)
                }
            } settings: { settings }
            Divider()
            DeviceScreen(symbol: "rectangle.portrait", selected: choice != nil,
                         refresh: reloadDevices, running: device != nil, busy: busy, problem: problem) {
                if let device {
                    AndroidScreen(device: device, preview: preview, refresh: reloadDevices, send: { send($0, to: device) })
                        .id(refresh).id(device.id)
                }
            }
            if device != nil {
                Divider()
                DeviceInput(text: $text, submit: {
                    guard let device, submission == nil, !text.isEmpty else { return }
                    let typed = text
                    let id = UUID()
                    submission = id
                    Task {
                        let failure: String?
                        do {
                            try await device.send(.type(typed))
                            failure = nil
                        } catch { failure = error.localizedDescription }
                        guard submission == id else { return }
                        submission = nil
                        problem = failure
                        if failure == nil, text == typed { text = "" }
                    }
                }, enter: {
                    if let device { send(.enter, to: device) }
                }, home: {
                    if let device { send(.home, to: device) }
                }, flutter: {
                    if let device { select(device.id) }
                }).disabled(busy)
            }
        }
        .task { await load() }
        .onAppear { text = preview.restoreInput(for: selection) }
        .onChange(of: text) { preview.updateInput(text, for: selection) }
        .onChange(of: selection) { problem = nil; submission = nil; text = ""; preview.clearInput() }
    }

    @ViewBuilder private var settings: some View {
        Picker("Back camera", selection: $camera) {
            Text("AVD default").tag(AndroidDisplay.Camera.configured)
            Text("Mac camera (webcam0)").tag(AndroidDisplay.Camera.webcam0)
            Text("Emulated camera").tag(AndroidDisplay.Camera.emulated)
            Text("Off").tag(AndroidDisplay.Camera.none)
        }
        Text("Camera override applies to the next emulator launch.").font(.caption)
        if let device, device.virtual {
            HStack {
                Menu("Rotation", systemImage: "rotate.right") {
                    Button("Automatic") { send(.rotate(nil), to: device) }
                    ForEach(0..<4) { n in Button { send(.rotate(n), to: device) } label: { Text(verbatim: "\(n * 90)°") } }
                }.labelStyle(.iconOnly).menuStyle(.button).buttonStyle(.glass).fixedSize().help("Rotation")
                TextField("Latitude", text: $latitude)
                TextField("Longitude", text: $longitude)
                DeviceButton("Set GPS", "location.fill") {
                    if let lat = Double(latitude), let lon = Double(longitude) { send(.gps(lat, lon), to: device) }
                }.disabled(Double(latitude) == nil || Double(longitude) == nil)
            }
        }
        Text("For real Bluetooth accessories, select a physical phone.").font(.caption).foregroundStyle(.secondary)
    }

    private func start() {
        guard !busy, let choice, choice.online == nil else { return }
        Task { await load(start: choice.name) }
    }

    private func reloadDevices() {
        Task { await load() }
    }

    private func load(start: String? = nil, stop: AndroidDisplay? = nil) async {
        guard !busy else { return }
        operation = start != nil ? "Starting…" : stop != nil ? "Stopping…" : "Loading…"
        problem = nil
        defer { operation = nil }
        do {
            if let start {
                let choice = camera
                camera = .configured
                _ = try await AndroidDisplay.start(start, camera: choice)
            }
            if let stop { try await stop.send(.stop) }
            var (online, available) = try await AndroidDisplay.list()
            // adb may still list the emulator briefly after acknowledging emu kill.
            if let stop {
                for _ in 0..<10 {
                    guard online.contains(where: { $0.id == stop.id }) else { break }
                    try await Task.sleep(for: .milliseconds(300))
                    (online, available) = try await AndroidDisplay.list()
                }
            }
            choices = AndroidChoice.choices(online, available: available)
            selection = AndroidChoice.selection(selection, in: choices)
            refresh = UUID()
        } catch { problem = error.localizedDescription }
    }

    private func send(_ action: AndroidDisplay.Action, to target: AndroidDisplay) {
        Task {
            do {
                try await target.send(action)
                if device?.id == target.id { problem = nil }
            } catch { if device?.id == target.id { problem = error.localizedDescription } }
        }
    }
}

actor DeviceFrame {
    private var previous: Data?

    func decode(_ data: Data) throws -> CGImage? {
        guard previous != data else { return nil }
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary)
        else { throw CocoaError(.fileReadCorruptFile) }
        previous = data
        return image
    }
}

private struct AndroidScreen: View {
    let device: AndroidDisplay
    let preview: DevicePreviewSettings
    let refresh: () -> Void
    let send: (AndroidDisplay.Action) -> Void
    @State private var image: NSImage?
    @State private var failure: String?

    var body: some View {
        ZStack {
            if let failure {
                VStack(spacing: 8) {
                    ScrollView {
                        Text(verbatim: failure).textSelection(.enabled)
                    }.frame(maxHeight: 120)
                    DeviceButton("Refresh", "arrow.clockwise", action: refresh)
                }.padding()
            } else if let image {
                DevicePreview(image: image, settings: preview, deviceID: device.id) {
                    Image(nsImage: image).resizable().scaledToFit()
                        .overlay {
                            GeometryReader { box in
                                Color.clear.contentShape(Rectangle()).gesture(DragGesture(minimumDistance: 0).onEnded { drag in
                                    guard box.size.width > 0, box.size.height > 0 else { return }
                                    func point(_ p: CGPoint) -> (Int, Int) {
                                        (Int(max(0, min(image.size.width - 1, p.x * image.size.width / box.size.width))),
                                         Int(max(0, min(image.size.height - 1, p.y * image.size.height / box.size.height))))
                                    }
                                    let (x, y) = point(drag.startLocation)
                                    let (a, b) = point(drag.location)
                                    send(hypot(drag.translation.width, drag.translation.height) < 6 ? .tap(x, y) : .swipe(x, y, a, b))
                                })
                            }
                        }
                }
            } else { Text("Waiting for its screen…").foregroundStyle(.secondary) }
        }.task {
            do {
                let decoder = DeviceFrame()
                while !Task.isCancelled {
                    let nextCapture = ContinuousClock.now + .milliseconds(200)
                    let data = try await device.capture()
                    try Task.checkCancellation()
                    if let frame = try await decoder.decode(data) {
                        try Task.checkCancellation()
                        image = NSImage(cgImage: frame, size: CGSize(width: frame.width, height: frame.height))
                    }
                    try await Task.sleep(until: nextCapture, clock: .continuous)
                }
            } catch { if !Task.isCancelled { failure = error.localizedDescription } }
        }
    }
}
