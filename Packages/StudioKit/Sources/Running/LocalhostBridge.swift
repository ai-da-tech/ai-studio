import Environments
import Foundation

/// What an app on a device of this Mac's needs to reach `localhost` as its run means it — the API the project's own
/// run serves, named as `--dart-define=API_BASE_URL=http://localhost:8080`, say:
/// - on an Android emulator or phone, `localhost` is the device itself: `adb reverse` gives it the Mac's port;
/// - with the project elsewhere — an SSH host, a Docker Sandbox, an Apple container — the server is there: the Mac's
///   port is forwarded to the host's (`HostPortForwards`).
public enum LocalhostBridge {
    /// The ports `localhost`, `127.0.0.1` or `[::1]` name with a port in `texts`, in order.
    public static func ports(in texts: [String]) -> [Int] {
        var ports: [Int] = []
        for text in texts {
            for match in text.matches(of: /(?i)(?:\blocalhost|\b127\.0\.0\.1|\[::1\]):(\d{2,5})\b/) {
                guard let port = Int(match.1), (1...65_535).contains(port), !ports.contains(port) else { continue }
                ports.append(port)
            }
        }
        return ports
    }

    /// Before an app named by `texts` starts on `device` of this Mac's: forwards its localhost ports from
    /// `projectHost` when the project is elsewhere, and reverses them into the device when it is an Android one.
    /// Returns what was done, a line each, for the run's output.
    public static func prepare(texts: [String], device: String?, projectHost: (any ProjectHost)?) async -> [String] {
        let ports = ports(in: texts)
        guard !ports.isEmpty else { return [] }
        var notes: [String] = []
        if let projectHost, !(projectHost is LocalHost) {
            var forwarded: [Int] = []
            for port in ports {
                switch await HostPortForwards.shared.forward(port, to: projectHost) {
                case .forwarded: forwarded.append(port)
                case .taken: notes.append(String(localized: "[localhost:\(port) is taken on this Mac by another program: the app reaches that one, not the project’s]"))
                case .direct: break
                }
            }
            if !forwarded.isEmpty {
                notes.append(String(localized: "[localhost:\(list(forwarded)) on this Mac is the project’s host’s, for the app]"))
            }
        }
        if let device, let serial = await AndroidReverse.serial(of: device) {
            let reversed = await AndroidReverse.reverse(ports, on: serial)
            if !reversed.isEmpty {
                notes.append(String(localized: "[localhost:\(list(reversed)) on \(serial) is this Mac’s (adb reverse)]"))
            }
        }
        return notes
    }

    static func list(_ ports: [Int]) -> String { ports.map(String.init).joined(separator: ", ") }
}

/// `adb reverse` for the Android devices and emulators of this Mac.
public enum AndroidReverse {
    /// adb: from the SDK `ANDROID_HOME` or `ANDROID_SDK_ROOT` names, Android Studio's, then Homebrew's.
    static func adb(environment: [String: String] = ProcessInfo.processInfo.environment, home: String = NSHomeDirectory()) -> String? {
        let roots = [environment["ANDROID_HOME"], environment["ANDROID_SDK_ROOT"], "\(home)/Library/Android/sdk"].compactMap { $0 }
        return (roots.map { "\($0)/platform-tools/adb" } + ["/opt/homebrew/bin/adb", "/usr/local/bin/adb"])
            .first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    /// The adb serial of `device` — Flutter's id of an Android device is its serial — when adb has it online.
    public static func serial(of device: String) async -> String? {
        let device = FlutterMacDevice.id(device) ?? device
        guard let adb = adb(), let listed = try? await LocalHost().run("\(quote(adb)) devices", in: "/", timeout: .seconds(20)) else { return nil }
        return online(in: listed.output).contains(device) ? device : nil
    }

    static func quote(_ word: String) -> String { "'" + word.replacingOccurrences(of: "'", with: "'\\''") + "'" }

    /// The serials `adb devices` lists as online.
    static func online(in output: String) -> [String] {
        output.split(whereSeparator: \.isNewline).dropFirst().compactMap { line in
            let fields = line.split(whereSeparator: \.isWhitespace)
            return fields.count >= 2 && fields[1] == "device" ? String(fields[0]) : nil
        }
    }

    /// Reverses each port on the device to the same port of this Mac; returns those that took.
    public static func reverse(_ ports: [Int], on serial: String) async -> [Int] {
        guard let adb = adb() else { return [] }
        var done: [Int] = []
        for port in ports {
            let result = try? await LocalHost().run("\(quote(adb)) -s \(quote(serial)) reverse tcp:\(port) tcp:\(port)", in: "/", timeout: .seconds(20))
            if result?.status == 0 { done.append(port) }
        }
        return done
    }
}
