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

struct DeviceToolbar<Actions: View>: View {
    @Binding var selection: String
    let ids: [String]
    let titles: [String: String]
    let running: Set<String>
    let allowsDeselection: Bool
    let details: String
    let busy: Bool
    let refresh: () -> Void
    @ViewBuilder let actions: () -> Actions

    var body: some View {
        HStack(spacing: 4) {
            Picker("Devices", selection: $selection) {
                if allowsDeselection || selection.isEmpty { Text("Select a device").tag("") }
                ForEach(ids, id: \.self) { id in
                    let label = MobileDeviceLabel.unique(titles[id] ?? id, id: id, titles: titles)
                    Text(verbatim: running.contains(id) ? "● " + label : label).tag(id)
                }
            }
            .labelsHidden()
            .frame(maxWidth: .infinity)
            .help(Text(verbatim: details))
            if busy { ProgressView().controlSize(.small) }
            actions()
            DeviceButton("Refresh", "arrow.clockwise", action: refresh)
        }
        .controlSize(.small)
        .buttonStyle(.glass)
        .disabled(busy)
        .padding(.horizontal, 12)
        .frame(height: 40)
    }
}

struct MobileDevices: View {
    let debugger: ProjectDebugger
    let targets: FlutterTargets
    let local: Bool
    @State private var android = false
    @State private var logs = false

    var body: some View {
        VStack(spacing: 8) {
            Picker("Mobile Devices", selection: $android) {
                Text(verbatim: "iOS").tag(false)
                Text(verbatim: "Android").tag(true)
            }.pickerStyle(.segmented).padding(.horizontal)
            if android {
                AndroidPanel(select: select)
            } else {
                SimulatorWindow(useForFlutter: select)
            }
            if let chosen = targets.chosen {
                Text(verbatim: "Flutter · " + (targets.chosenDevice?.name ?? chosen))
                    .font(.caption).lineLimit(1).help("Target for the next Flutter launch")
            }
            if let run = debugger.shownSession, run.isFlutterApp, run.isLive {
                Divider()
                VStack(alignment: .leading, spacing: 6) {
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
                        Text(verbatim: reason).foregroundStyle(.red).lineLimit(2)
                    }
                    DisclosureGroup("Debug Console", isExpanded: $logs) {
                        if logs {
                            ScrollView { Text(verbatim: String(run.console.text.suffix(4000))).textSelection(.enabled) }
                                .font(.system(.caption, design: .monospaced)).frame(height: 110)
                        }
                    }
                }.padding(.horizontal)
            }
        }
        .frame(maxHeight: .infinity, alignment: .top)
        .controlSize(.small).padding(.vertical, 8)
        .onAppear { android = targets.chosenDevice?.platform.hasPrefix("android") == true }
    }

    private func select(_ id: String) {
        targets.chosen = local ? id : FlutterMacDevice.named(id)
    }
}

private struct AndroidPanel: View {
    let select: (String) -> Void
    @State private var devices: [AndroidDisplay] = []
    @State private var available: [String] = []
    @State private var serial = ""
    @State private var camera = AndroidDisplay.Camera.configured
    @State private var busy = false
    @State private var problem: String?
    @State private var text = ""
    @State private var latitude = ""
    @State private var longitude = ""
    @State private var confirmStop = false
    @State private var refresh = UUID()
    private var device: AndroidDisplay? { devices.first { $0.id == serial } }

    var body: some View {
        VStack(spacing: 8) {
            DeviceToolbar(selection: $serial, ids: devices.map(\.id),
                          titles: Dictionary(uniqueKeysWithValues: devices.map { ($0.id, MobileDeviceLabel.android($0.name)) }),
                          running: Set(devices.map(\.id)), allowsDeselection: true,
                          details: device.map { "\($0.name) · \($0.id)" } ?? "", busy: busy,
                          refresh: { Task { await load() } }) {
                if let device, device.virtual {
                    DeviceButton("Shut Down", "power") { confirmStop = true }.foregroundStyle(.red)
                        .confirmationDialog("Shut Down", isPresented: $confirmStop) {
                            Button("Shut Down", role: .destructive) { send(.stop, to: device) }
                        }
                }
                Menu("Start", systemImage: "play.fill") {
                    Picker("Back camera", selection: $camera) {
                        Text("AVD default").tag(AndroidDisplay.Camera.configured)
                        Text("Mac camera (webcam0)").tag(AndroidDisplay.Camera.webcam0)
                        Text("Emulated camera").tag(AndroidDisplay.Camera.emulated)
                        Text("Off").tag(AndroidDisplay.Camera.none)
                    }
                    Divider()
                    ForEach(available, id: \.self) { name in
                        Button(MobileDeviceLabel.android(name)) { Task { await load(start: name) } }.help(Text(verbatim: name))
                    }
                }.labelStyle(.iconOnly).menuStyle(.button).buttonStyle(.glass).fixedSize().foregroundStyle(.green).help("Start").disabled(available.isEmpty)
            }
            if camera != .configured {
                Text("Camera override applies to the next emulator launch.").font(.caption)
            }
            if let problem { Text(verbatim: problem).foregroundStyle(.red).textSelection(.enabled).lineLimit(3) }
            if let device {
                AndroidScreen(device: device, send: { send($0, to: device) }).id(refresh).id(device.id)
                HStack {
                    TextField("Type into the focused field", text: $text).onSubmit {
                        send(.type(text), to: device)
                        text = ""
                    }
                    DeviceButton("Return", "return") { send(.enter, to: device) }
                    DeviceButton("Home", "house") { send(.home, to: device) }
                    DeviceButton("Use for Flutter", "target") { select(device.id) }.foregroundStyle(Color.accentColor)
                }.controlSize(.small).padding(.horizontal, 10)
                if device.virtual {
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
                    }.padding(.horizontal)
                }
            } else {
                ContentUnavailableView("Select a device", systemImage: "candybarphone",
                    description: Text("Start an emulator or connect an Android phone with USB debugging."))
            }
            Text("For real Bluetooth accessories, select a physical phone.").font(.caption).foregroundStyle(.secondary)
        }.task { await load() }
    }

    private func load(start: String? = nil) async {
        busy = true
        defer { busy = false }
        do {
            if let start {
                let choice = camera
                camera = .configured
                serial = try await AndroidDisplay.start(start, camera: choice).id
            }
            (devices, available) = try await AndroidDisplay.list()
            if device == nil { serial = "" }
            refresh = UUID()
            problem = nil
        } catch { problem = error.localizedDescription }
    }

    private func send(_ action: AndroidDisplay.Action, to target: AndroidDisplay) {
        Task {
            do {
                try await target.send(action)
                guard serial == target.id else { return }
                problem = nil
                if case .stop = action { serial = ""; await load() }
            } catch { if serial == target.id { problem = error.localizedDescription } }
        }
    }
}

private struct AndroidScreen: View {
    let device: AndroidDisplay
    let send: (AndroidDisplay.Action) -> Void
    @State private var image: NSImage?
    @State private var failure: String?

    var body: some View {
        ZStack {
            Color.black
            if let failure {
                Text(verbatim: failure).foregroundStyle(.white).padding()
            } else if let image {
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
            } else { ProgressView() }
        }.task {
            do {
                while !Task.isCancelled {
                    let nextCapture = ContinuousClock.now + .milliseconds(200)
                    let data = try await device.capture()
                    try Task.checkCancellation()
                    guard let frame = NSImage(data: data), let rep = frame.representations.first else {
                        throw CocoaError(.fileReadCorruptFile)
                    }
                    frame.size = CGSize(width: rep.pixelsWide, height: rep.pixelsHigh)
                    image = frame
                    try await Task.sleep(until: nextCapture, clock: .continuous)
                }
            } catch { if !Task.isCancelled { failure = error.localizedDescription } }
        }
    }
}
