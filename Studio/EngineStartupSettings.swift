import Environments
import SwiftUI

struct EngineStartupPicker: View {
    private let title: LocalizedStringKey
    @AppStorage private var automatic: Bool

    init(_ engine: EngineStartup, _ title: LocalizedStringKey) {
        self.title = title
        _automatic = AppStorage(wrappedValue: false, engine.rawValue)
    }

    var body: some View {
        Picker(title, selection: $automatic) {
            Text("Manual").tag(false)
            Text("Automatic").tag(true)
        }
        .pickerStyle(.segmented)
    }
}

struct EngineStartupSection: View {
    var body: some View {
        Section {
            EngineStartupPicker(.docker, "Docker")
            EngineStartupPicker(.intel, "Intel · QEMU")
            EngineStartupPicker(.sandboxes, "Docker Sandboxes")
        } header: {
            Text("Container and sandbox engines")
        } footer: {
            Text("Automatic starts the engine when AI Studio opens. Manual requires you to press Start. Set up QEMU in Containers first. Quitting AI Studio stops its engines and running workloads. Images and volumes are kept.")
        }
    }
}
