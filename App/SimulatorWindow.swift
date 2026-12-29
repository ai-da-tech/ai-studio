import AppKit
import BuiltinTools
import StudioArt
import SwiftUI

/// Window → Simulator: a simulator's screen as it changes, to watch what an agent does there and take over — a click
/// taps, a drag swipes, typed text goes to the focused field, and Home, Lock and Return are at hand. Simulators run
/// without a window of their own, so this is where one is seen. Through AXe, installed from Components.
struct SimulatorWindow: View {
    let useForFlutter: ((String) -> Void)?
    @AppStorage private var udid: String

    init(useForFlutter: ((String) -> Void)? = nil) {
        self.useForFlutter = useForFlutter
        _udid = AppStorage(wrappedValue: "", useForFlutter == nil ? "simulator.device" : "mobile.ios.device")
    }

    @State private var devices: [SimulatorStream.Device] = []
    @State private var frame: NSImage?
    @State private var stream: SimulatorStream?
    @State private var screen: CGSize?
    @State private var problem: String?
    @State private var busy = false
    @State private var text = ""
    @Environment(\.openWindow) private var openWindow
    private var axe: URL? {
        #if DEBUG
        // `-StudioAXe <path>` uses that AXe, so a copy started for screenshots installs nothing.
        if let path = UserDefaults.standard.string(forKey: "StudioAXe") { return URL(filePath: path) }
        #endif
        return ToolUpdates.axe.installed?.executable
    }

    var body: some View {
        Group {
            if axe == nil {
                ContentUnavailableView {
                    Label("AXe isn’t installed", systemImage: "iphone")
                } description: {
                    Text("AI Studio shows and drives simulators through AXe, installed from its releases.")
                } actions: {
                    #if EDITOR_ONLY
                    Button("Open Simulator") {
                        if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.iphonesimulator") {
                            NSWorkspace.shared.open(url)
                        }
                    }
                    #else
                    Button("Components…") { openWindow(id: "components") }
                        .buttonStyle(.glassProminent)
                    #endif
                }
            } else {
                VStack(spacing: 0) {
                    toolbar
                    Rectangle().fill(StudioColor.hairline).frame(height: 1)
                    screenView
                    Rectangle().fill(StudioColor.hairline).frame(height: 1)
                    typingBar
                }
            }
        }
        .frame(minWidth: 380, idealWidth: 460, minHeight: useForFlutter == nil ? 640 : 240, idealHeight: useForFlutter == nil ? 900 : 480)
        .task { await loadDevices() }
        .onChange(of: udid) { restart() }
        .onDisappear { stopStream() }
    }

    private var selected: SimulatorStream.Device? { devices.first { $0.udid == udid } }

    private var toolbar: some View {
        HStack(spacing: 4) {
            Picker("Simulator", selection: $udid) {
                if devices.isEmpty { Text("No simulators").tag("") }
                ForEach(devices) { device in
                    Text(verbatim: "\(device.isBooted ? "● " : "")\(device.name) (\(device.runtime))").tag(device.udid)
                }
            }
            .labelsHidden()
            .frame(maxWidth: 260)
            if busy { ProgressView().controlSize(.small) }
            Spacer()
            if let selected {
                if selected.isBooted {
                    DeviceButton("Home", "house") { press("home") }
                    DeviceButton("Lock", "lock") { press("lock") }
                    DeviceButton("Scroll Down", "arrow.up") { swipe(up: true) }
                    DeviceButton("Scroll Up", "arrow.down") { swipe(up: false) }
                    DeviceButton("Shut Down", "power") { Task { await power(on: false) } }.foregroundStyle(.red)
                } else {
                    DeviceButton("Start", "play.fill") { Task { await power(on: true) } }.foregroundStyle(.green)
                }
            }
            DeviceButton("Refresh", "arrow.clockwise") { Task { await loadDevices() } }
        }
        .controlSize(.small)
        .buttonStyle(.glass)
        .disabled(busy)
        .padding(.horizontal, 12)
        .frame(height: 40)
    }

    @ViewBuilder private var screenView: some View {
        ZStack {
            Color.black.opacity(0.85)
            if let frame, selected?.isBooted == true {
                GeometryReader { geometry in
                    let fitted = fit(frame.size, in: geometry.size)
                    Image(nsImage: frame)
                        .resizable()
                        .frame(width: fitted.width, height: fitted.height)
                        .position(x: geometry.size.width / 2, y: geometry.size.height / 2)
                        .gesture(DragGesture(minimumDistance: 0).onEnded { drag in
                            let origin = CGPoint(x: (geometry.size.width - fitted.width) / 2, y: (geometry.size.height - fitted.height) / 2)
                            touched(from: drag.startLocation, to: drag.location, origin: origin, fitted: fitted)
                        })
                }
            } else {
                VStack(spacing: 8) {
                    Image(systemName: "iphone").font(.system(size: 40)).foregroundStyle(.secondary)
                    Text(selected == nil ? "Pick a simulator." : selected?.isBooted == true ? "Waiting for its screen…" : "It isn’t running.")
                        .foregroundStyle(.secondary)
                }
            }
            if let problem {
                VStack {
                    Spacer()
                    Text(verbatim: problem)
                        .font(.caption)
                        .padding(8)
                        .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 8))
                        .textSelection(.enabled)
                        .padding(10)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var typingBar: some View {
        HStack(spacing: 8) {
            if selected?.isBooted == true { SimulatorSharing(device: udid).id(udid) }
            TextField("Type into the focused field", text: $text)
                .textFieldStyle(.roundedBorder)
                .onSubmit { send(text) }
            DeviceButton("Return", "return") { press("return") }
            DeviceButton("Delete Backward", "delete.left") { press("backspace") }
            if let useForFlutter {
                DeviceButton("Use for Flutter", "target") { useForFlutter(udid) }.foregroundStyle(Color.accentColor)
            }
        }
        .controlSize(.small)
        .disabled(selected?.isBooted != true)
        .padding(10)
    }

    // MARK: Doing

    private func hands() -> SimulatorHands? {
        guard let axe, let selected, selected.isBooted else { return nil }
        return SimulatorHands(axe: axe, udid: selected.udid)
    }

    /// A click taps where it is; a drag swipes along it. In the screen's points, from the picture's.
    private func touched(from start: CGPoint, to end: CGPoint, origin: CGPoint, fitted: CGSize) {
        guard let hands = hands(), let screen else { return }
        func point(_ location: CGPoint) -> CGPoint {
            CGPoint(x: min(max((location.x - origin.x) / fitted.width, 0), 1) * screen.width,
                    y: min(max((location.y - origin.y) / fitted.height, 0), 1) * screen.height)
        }
        let distance = hypot(end.x - start.x, end.y - start.y)
        Task {
            let failure = distance < 6 ? await hands.tap(point(end)) : await hands.swipe(from: point(start), to: point(end))
            problem = failure
        }
    }

    private func swipe(up: Bool) {
        guard let hands = hands(), let screen else { return }
        let x = screen.width / 2
        let (from, to) = up ? (screen.height * 0.7, screen.height * 0.3) : (screen.height * 0.3, screen.height * 0.7)
        Task { problem = await hands.swipe(from: CGPoint(x: x, y: from), to: CGPoint(x: x, y: to)) }
    }

    private func press(_ button: String) {
        guard let hands = hands() else { return }
        Task { problem = await hands.press(button) }
    }

    private func send(_ typed: String) {
        guard let hands = hands(), !typed.isEmpty else { return }
        text = ""
        Task { problem = await hands.type(typed) }
    }

    private func power(on: Bool) async {
        guard let selected else { return }
        busy = true
        problem = on ? await SimulatorHands.boot(selected.udid) : await SimulatorHands.shutDown(selected.udid)
        busy = false
        await loadDevices()
    }

    private func loadDevices() async {
        let all = await SimulatorStream.devices()
        devices = useForFlutter == nil ? all : all.filter { $0.runtime.hasPrefix("iOS") }
        if selected == nil {
            udid = devices.first(where: { $0.isBooted })?.udid ?? devices.first?.udid ?? ""
        }
        restart()
    }

    // MARK: The stream

    private func restart() {
        stopStream()
        frame = nil
        screen = nil
        guard let axe, let selected, selected.isBooted else { return }
        let udid = selected.udid
        Task {
            let size = await SimulatorHands(axe: axe, udid: udid).screenSize()
            if self.udid == udid { screen = size }
        }
        do {
            stream = try SimulatorStream(axe: axe, udid: udid) { data in
                Task { @MainActor in
                    guard self.udid == udid, let image = NSImage(data: data) else { return }
                    frame = image
                }
            } onEnd: { message in
                Task { @MainActor in
                    guard self.udid == udid else { return }
                    if !message.isEmpty { problem = message }
                }
            }
            problem = nil
        } catch {
            problem = error.localizedDescription
        }
    }

    private func stopStream() {
        stream?.stop()
        stream = nil
    }

    private func fit(_ image: CGSize, in box: CGSize) -> CGSize {
        guard image.width > 0, image.height > 0 else { return box }
        let scale = min(box.width / image.width, box.height / image.height)
        return CGSize(width: image.width * scale, height: image.height * scale)
    }
}
