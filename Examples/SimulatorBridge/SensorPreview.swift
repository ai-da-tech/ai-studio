#if DEBUG && targetEnvironment(simulator) && os(iOS)
import SwiftUI

struct SensorPreview: View {
    @Environment(\.scenePhase) private var phase
    @State private var image: UIImage?
    @State private var event = ""
    @State private var failed = false

    var body: some View {
        VStack {
            Text(verbatim: Bundle.main.bundleIdentifier ?? "").textSelection(.enabled)
            if let image { Image(uiImage: image).resizable().scaledToFit() }
            Text(verbatim: event).textSelection(.enabled)
            if failed { Image(systemName: "exclamationmark.triangle") }
        }
        .task(id: phase) {
            guard phase == .active else { return }
            let client = StudioSimulatorClient()
            failed = false
            do {
                while !Task.isCancelled {
                    let sample = try await client.poll()
                    try Task.checkCancellation()
                    image = sample.jpeg.flatMap { UIImage(data: $0) }
                    if let ble = sample.bluetooth {
                        event = "\(ble.name ?? "") \(ble.rssi) dBm\n\(ble.identifier)\n\(ble.services.joined(separator: ", "))"
                    } else {
                        event = sample.notification?.base64EncodedString() ?? ""
                    }
                    try await Task.sleep(for: .milliseconds(200))
                }
            } catch { failed = !Task.isCancelled }
            image = nil
            event = ""
            await client.stop()
        }
    }
}
#endif
