import AVFoundation
import BuiltinTools
import SwiftUI

struct SimulatorSharing: View {
    let device: String
    @State private var bundle = ""
    @State private var camera = false
    @State private var bluetooth = false
    @State private var notify = false
    @State private var peripheral = ""
    @State private var service = ""
    @State private var characteristic = ""
    private var subscription: SimulatorSensors.Subscription? {
        guard bluetooth && notify else { return nil }
        return .init(device: peripheral, service: service, characteristic: characteristic)
    }

    @State private var expanded = false
    @State private var failed = false
    @State private var request: UUID?
    @State private var sensors: SimulatorSensors?

    var body: some View {
        VStack {
            if request != nil {
                HStack {
                    if sensors == nil { ProgressView().controlSize(.small) }
                    if camera { Image(systemName: "camera.fill") }
                    if bluetooth { Image(systemName: "antenna.radiowaves.left.and.right") }
                    Text(verbatim: bundle).lineLimit(1).truncationMode(.middle)
                        .frame(maxWidth: 88).help(Text(verbatim: bundle))
                    DeviceButton("Stop sharing", "stop.circle.fill") { stop() }.foregroundStyle(.red)
                }
            } else {
                DeviceButton("Share Mac sensors", "sensor.fill") { expanded.toggle() }
                    .popover(isPresented: $expanded) {
                        VStack(alignment: .leading) {
                            TextField("Test app bundle ID", text: $bundle)
                            Toggle("Share Mac camera", isOn: $camera)
                            Toggle("Share Bluetooth LE", isOn: $bluetooth)
                            if bluetooth {
                                Toggle("Subscribe to GATT notifications", isOn: $notify)
                                if notify {
                                    TextField("Peripheral UUID", text: $peripheral)
                                    TextField("Service UUID", text: $service)
                                    TextField("Characteristic UUID", text: $characteristic)
                                } else {
                                    Text("Share BLE advertisements").font(.caption)
                                }
                            }
                            Button("Start sharing") {
                                expanded = false
                                failed = false
                                request = UUID()
                            }.disabled(bundle.isEmpty || !(camera || bluetooth) || (bluetooth && notify && subscription == nil))
                        }.padding().frame(width: 300)
                    }
            }
        }
        .task(id: request) {
            guard let id = request else { return }
            do {
                let bridge = try await SimulatorBridge.pair(device: device, bundle: bundle)
                try Task.checkCancellation()
                if camera {
                    guard await AVCaptureDevice.requestAccess(for: .video) else { throw CocoaError(.userCancelled) }
                }
                guard !Task.isCancelled, request == id else { return }
                let session = SimulatorSensors(bridge: bridge) {
                    Task { @MainActor in
                        guard request == id else { return }
                        failed = true
                        stop()
                    }
                }
                sensors = session
                session.start(camera: camera, bluetooth: bluetooth, subscription: subscription)
            } catch {
                if request == id { failed = true; stop() }
            }
        }
        .onDisappear { stop() }
        .alert("Check the test app, sensor permissions and connection.", isPresented: $failed) {}
    }

    private func stop() {
        request = nil
        sensors?.stop()
        sensors = nil
    }
}
