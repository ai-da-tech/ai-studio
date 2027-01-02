import AppKit
import BuiltinTools
import SwiftUI

/// Window → Simulator: a simulator's screen as it changes, to watch what an agent does there and take over — a click
/// taps, a drag swipes, typed text goes to the focused field, and Home, Lock and Return are at hand. Simulators run
/// without a window of their own, so this is where one is seen. Through AXe, installed from Components.
struct SimulatorWindow: View {
    let useForFlutter: ((String) -> Void)?
    @AppStorage private var udid: String

    @State private var preview: DevicePreviewSettings

    init(useForFlutter: ((String) -> Void)? = nil, preview: DevicePreviewSettings = DevicePreviewSettings()) {
        _preview = State(initialValue: preview)
        self.useForFlutter = useForFlutter
        _udid = AppStorage(wrappedValue: "", useForFlutter == nil ? "simulator.device" : "mobile.ios.device")
    }

    @State private var devices: [SimulatorStream.Device] = []
    @State private var frame: NSImage?
    @State private var stream: SimulatorStream?
    @State private var decoder: Task<Void, Never>?
    @State private var visible = false
    @State private var streamID = UUID()
    @State private var screen: CGSize?
    @State private var streamFailure: String?
    @State private var problem: String?
    @State private var operation: LocalizedStringKey?
    private var busy: Bool { operation != nil }
    @State private var text = ""
    @State private var submission: UUID?
    @Environment(\.openWindow) private var openWindow
    private var axe: URL? {
        #if DEBUG
        // `-StudioAXe <path>` uses that AXe, so a copy started for screenshots installs nothing.
        if let path = UserDefaults.standard.string(forKey: "StudioAXe") { return URL(filePath: path) }
        #endif
        return ToolUpdates.axe.installed?.executable
    }

    var body: some View {
        VStack(spacing: 0) {
            toolbar
            Divider()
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
                screenView
                if selected?.isBooted == true {
                    Divider()
                    typingBar
                }
            }
        }
        .frame(minWidth: 380, idealWidth: 460, minHeight: useForFlutter == nil ? 640 : 240, idealHeight: useForFlutter == nil ? 900 : 480)
        .task { visible = true; await loadDevices() }
        .onAppear { text = preview.restoreInput(for: udid) }
        .onChange(of: text) { preview.updateInput(text, for: udid) }
        .onChange(of: udid) { problem = nil; submission = nil; text = ""; preview.clearInput(); restart() }
        .onDisappear { visible = false; stopStream() }
    }

    private var selected: SimulatorStream.Device? { devices.first { $0.udid == udid } }

    private var toolbar: some View {
        DeviceToolbar(selection: $udid, ids: devices.map(\.id),
                      titles: Dictionary(uniqueKeysWithValues: devices.map {
                          ($0.id, MobileDeviceLabel.simulator(name: $0.name, type: $0.deviceType, runtime: $0.runtime))
                      }),
                      running: Set(devices.filter(\.isBooted).map(\.id)),
                      details: selected.map { "\($0.name) · \($0.udid)" } ?? "", operation: operation,
                      refresh: reloadDevices) {
            if selected?.isBooted == true {
                DeviceInspectorButton(target: .simulator(udid))
                DeviceButton("Shut Down", "power") { Task { await power(on: false) } }.foregroundStyle(.red)
            } else {
                DeviceButton("Start", "play.fill") { Task { await power(on: true) } }
                    .foregroundStyle(.green).disabled(selected == nil)
            }
        } settings: {
            Group {
                Button("Delete Backward") { press("backspace") }
                Button("Lock") { press("lock") }
                Button("Scroll Down") { swipe(up: true) }
                Button("Scroll Up") { swipe(up: false) }
            }.disabled(selected?.isBooted != true)
        }
    }

    private var screenView: some View {
        DeviceScreen(selected: selected != nil,
                     running: selected?.isBooted == true && streamFailure == nil,
                     busy: busy, problem: streamFailure ?? problem) {
            if let frame, selected?.isBooted == true {
                DevicePreview(image: frame, settings: preview, deviceID: udid) {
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
                }
            } else {
                Text("Waiting for its screen…").foregroundStyle(.secondary)
            }
        }
    }

    private var typingBar: some View {
        HStack(spacing: 0) {
            if selected?.isBooted == true { SimulatorSharing(device: udid).id(udid).padding(.leading, 10) }
            DeviceInput(text: $text, submitting: submission != nil, submit: { send(text) }, enter: { press("return") },
                        home: { press("home") }, flutter: useForFlutter.map { select in { select(udid) } })
        }
        .controlSize(.small)
        .disabled(selected?.isBooted != true || busy)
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
        guard submission == nil else { return }
        let id = UUID()
        submission = id
        Task {
            let failure = await hands.type(typed)
            guard submission == id else { return }
            submission = nil
            problem = failure
            if failure == nil, text == typed { text = "" }
        }
    }

    private func power(on: Bool) async {
        guard let selected, !busy else { return }
        operation = on ? "Starting…" : "Stopping…"
        if !on { stopStream() }
        problem = on ? await SimulatorHands.boot(selected.udid) : await SimulatorHands.shutDown(selected.udid)
        await loadDevices()
    }

    private func reloadDevices() {
        guard !busy else { return }
        problem = nil
        Task { await loadDevices() }
    }

    private func loadDevices() async {
        if !busy { operation = "Loading…" }
        defer { operation = nil }
        let all = await SimulatorStream.devices()
        guard visible, !Task.isCancelled else { return }
        devices = useForFlutter == nil ? all : all.filter { $0.runtime.hasPrefix("iOS") }
        if selected == nil {
            let next = devices.first(where: { $0.isBooted })?.udid ?? devices.first?.udid ?? ""
            if udid != next {
                udid = next
                return // onChange starts the stream once for the new selection.
            }
        }
        restart()
    }

    // MARK: The stream

    private func restart() {
        stopStream()
        guard visible, let axe, let selected, selected.isBooted else { return }
        let udid = selected.udid
        let session = streamID
        Task {
            let size = await SimulatorHands(axe: axe, udid: udid).screenSize()
            if streamID == session { screen = size }
        }
        do {
            // Drop stale frames when decoding or drawing falls behind the simulator.
            let (frames, input) = AsyncStream<Data>.makeStream(bufferingPolicy: .bufferingNewest(1))
            stream = try SimulatorStream(axe: axe, udid: udid) { data in
                input.yield(data)
            } onEnd: { message in
                input.finish()
                Task { @MainActor in
                    guard streamID == session, self.udid == udid else { return }
                    stopStream()
                    streamFailure = message.isEmpty ? String(localized: "Simulator screen stream ended.") : message
                }
            }
            decoder = Task {
                let framesDecoder = DeviceFrame()
                for await data in frames {
                    guard !Task.isCancelled else { return }
                    guard let image = try? await framesDecoder.decode(data) else { continue }
                    guard !Task.isCancelled, streamID == session, self.udid == udid else { return }
                    frame = NSImage(cgImage: image, size: CGSize(width: image.width, height: image.height))
                }
            }
            problem = nil
        } catch {
            stopStream()
            streamFailure = error.localizedDescription
        }
    }

    private func stopStream() {
        // Ignore late frames and AXe diagnostics from an intentionally stopped stream.
        streamID = UUID()
        decoder?.cancel()
        decoder = nil
        frame = nil
        screen = nil
        streamFailure = nil
        stream?.stop()
        stream = nil
    }

    private func fit(_ image: CGSize, in box: CGSize) -> CGSize {
        guard image.width > 0, image.height > 0 else { return box }
        let scale = min(box.width / image.width, box.height / image.height)
        return CGSize(width: image.width * scale, height: image.height * scale)
    }
}
