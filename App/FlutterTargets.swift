import AppKit
import Environments
import Observation
import Running
import StudioArt
import SwiftUI

/// A project's Flutter devices: those Flutter sees, the simulators and emulators it can start, and the one its
/// apps run and debug on, kept per project.
@MainActor
@Observable
final class FlutterTargets {
    private(set) var devices: [FlutterDevices.Device] = []
    private(set) var emulators: [FlutterDevices.Emulator] = []
    private(set) var loading = false
    private(set) var launching: String?
    private(set) var errorMessage: String?
    /// The device's id; nil lets the app run where it usually does (the desktop, or Chrome for a web app).
    var chosen: String? {
        didSet { UserDefaults.standard.set(chosen, forKey: key) }
    }

    private let key: String

    init(projectID: UUID) {
        key = "FlutterDevice.\(projectID.uuidString)"
        chosen = UserDefaults.standard.string(forKey: key)
    }

    var chosenDevice: FlutterDevices.Device? { devices.first { $0.id == chosen } }

    func refresh(in folder: String, on host: any ProjectHost) async {
        guard !loading else { return }
        loading = true
        defer { loading = false }
        do {
            async let devices = FlutterDevices.devices(in: folder, on: host)
            async let emulators = FlutterDevices.emulators(in: folder, on: host)
            (self.devices, self.emulators) = try await (devices, emulators)
            errorMessage = nil
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    /// Starts the simulator or emulator and, once it has booted, picks it.
    func launch(_ emulator: FlutterDevices.Emulator, in folder: String, on host: any ProjectHost) async {
        launching = emulator.id
        defer { launching = nil }
        do {
            let before = Set(devices.map(\.id))
            try await FlutterDevices.launch(emulator, in: folder, on: host)
            // It takes a while to show among the devices.
            for _ in 0..<20 {
                try await Task.sleep(for: .seconds(3))
                await refresh(in: folder, on: host)
                if let new = emulator.launchedDevice(in: devices, excluding: before) {
                    chosen = new.id
                    return
                }
            }
            if errorMessage == nil {
                errorMessage = String(localized: "Couldn’t identify the launched emulator. Refresh and select a device.")
            }
        } catch is CancellationError {
            return
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}

/// The Flutter package a Dart file on this Mac belongs to: the nearest folder above it with a pubspec.yaml
/// that depends on the Flutter SDK.
func flutterPackageRoot(of file: URL) -> URL? {
    var folder = file.deletingLastPathComponent()
    while folder.path(percentEncoded: false) != "/" {
        let pubspec = folder.appending(path: "pubspec.yaml")
        if let text = try? String(contentsOf: pubspec, encoding: .utf8) {
            return text.range(of: #"(?m)^\s+sdk:\s*flutter"#, options: .regularExpression) != nil ? folder : nil
        }
        folder = folder.deletingLastPathComponent()
    }
    return nil
}

/// The device menu over a Flutter file: where Run and Debug go, the simulators and emulators to start, and
/// the app's native projects in Xcode and Android Studio.
struct FlutterDeviceMenu: View {
    let targets: FlutterTargets
    /// The package's folder as the host sees it.
    let folder: String
    let host: any ProjectHost
    /// The package on this Mac, for the native projects; nil on other hosts.
    let localRoot: URL?

    var body: some View {
        Menu {
            Button {
                targets.chosen = nil
            } label: {
                Label("Automatic (desktop or Chrome)", systemImage: targets.chosen == nil ? "checkmark" : "sparkles")
            }
            if !targets.devices.isEmpty {
                Section("Devices") {
                    ForEach(targets.devices) { device in
                        Button {
                            targets.chosen = device.id
                        } label: {
                            Label(device.name + (device.isEmulator ? String(localized: " (simulator)") : ""),
                                  systemImage: targets.chosen == device.id ? "checkmark" : device.symbol)
                        }
                    }
                }
            }
            if !targets.emulators.isEmpty {
                Section("Start") {
                    ForEach(targets.emulators) { emulator in
                        Button {
                            Task { await targets.launch(emulator, in: folder, on: host) }
                        } label: {
                            Label(emulator.name, systemImage: emulator.platform == "ios" ? "iphone" : "candybarphone")
                        }
                        .disabled(targets.launching != nil)
                    }
                }
            }
            if let message = targets.errorMessage {
                Text(verbatim: message)
            }
            if let localRoot {
                Section("Open the Native Project") {
                    ForEach(NativeProject.all(in: localRoot), id: \.title) { native in
                        Button(native.title, systemImage: native.symbol) { native.open() }
                            .disabled(!native.isAvailable)
                    }
                }
            }
            Divider()
            Button("Look for Devices Again", systemImage: "arrow.clockwise") {
                Task { await targets.refresh(in: folder, on: host) }
            }
        } label: {
            HStack(spacing: 4) {
                if targets.loading || targets.launching != nil {
                    ProgressView().controlSize(.mini)
                } else {
                    Image(systemName: targets.chosenDevice?.symbol ?? "sparkles")
                }
                Text(verbatim: targets.launching.map { _ in String(localized: "Starting…") } ?? targets.chosenDevice?.name ?? targets.chosen ?? String(localized: "Automatic"))
            }
        }
        .menuStyle(.button)
        .controlSize(.small)
        .fixedSize()
        .help(targets.errorMessage ?? String(localized: "The device Flutter runs and debugs the app on"))
        .task(id: folder) { if targets.devices.isEmpty { await targets.refresh(in: folder, on: host) } }
    }
}

/// A Flutter app's native project for one platform, opened in its IDE.
struct NativeProject {
    let title: String
    let symbol: String
    let target: URL
    let application: String

    var isAvailable: Bool {
        FileManager.default.fileExists(atPath: target.path(percentEncoded: false))
            && NSWorkspace.shared.urlForApplication(withBundleIdentifier: application) != nil
    }

    func open() {
        guard let app = NSWorkspace.shared.urlForApplication(withBundleIdentifier: application) else { return }
        NSWorkspace.shared.open([target], withApplicationAt: app, configuration: NSWorkspace.OpenConfiguration())
    }

    /// iOS and macOS in Xcode (the workspace CocoaPods or Swift Package Manager made, else the project), Android
    /// in Android Studio; only the platforms the app has.
    static func all(in root: URL) -> [NativeProject] {
        func xcode(_ platform: String, _ title: String, _ symbol: String) -> NativeProject? {
            let folder = root.appending(path: platform)
            guard FileManager.default.fileExists(atPath: folder.path(percentEncoded: false)) else { return nil }
            let workspace = folder.appending(path: "Runner.xcworkspace")
            let target = FileManager.default.fileExists(atPath: workspace.path(percentEncoded: false)) ? workspace : folder.appending(path: "Runner.xcodeproj")
            return NativeProject(title: title, symbol: symbol, target: target, application: "com.apple.dt.Xcode")
        }
        var all = [xcode("ios", String(localized: "iOS in Xcode"), "iphone"), xcode("macos", String(localized: "macOS in Xcode"), "desktopcomputer")].compactMap { $0 }
        let android = root.appending(path: "android")
        if FileManager.default.fileExists(atPath: android.path(percentEncoded: false)) {
            let installed = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.google.android.studio") != nil
            all.append(NativeProject(title: installed ? String(localized: "Android in Android Studio") : String(localized: "Android in Android Studio (not installed)"),
                                     symbol: "candybarphone", target: android, application: "com.google.android.studio"))
        }
        return all
    }
}
