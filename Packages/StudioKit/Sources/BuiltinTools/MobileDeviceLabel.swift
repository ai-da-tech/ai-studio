import Foundation

public enum MobileDeviceLabel {
    public static func simulator(name: String, type: String, runtime: String) -> String {
        let prefix = "com.apple.CoreSimulator.SimDeviceType."
        let model = type.hasPrefix(prefix) ? String(type.dropFirst(prefix.count)).replacingOccurrences(of: "-", with: " ") : ""
        let generated = name.range(of: #"^AI Studio [0-9A-Fa-f]{8}( — |$)"#, options: .regularExpression) != nil
        let title = generated ? model : name
        return [title, runtime].filter { !$0.isEmpty }.joined(separator: " · ")
    }

    public static func flutterSimulator(_ id: String, titles: [String: String]) -> String {
        titles[id] ?? titles[id.uppercased()] ?? "iOS · " + String(id.prefix(8))
    }

    public static func iosTitles(_ devices: [SimulatorStream.Device]) -> [String: String] {
        let titles = Dictionary(uniqueKeysWithValues: devices.filter { $0.runtime.hasPrefix("iOS") }.map {
            ($0.udid, simulator(name: $0.name, type: $0.deviceType, runtime: $0.runtime))
        })
        return titles.reduce(into: [:]) { result, pair in
            result[pair.key] = unique(pair.value, id: pair.key, titles: titles)
        }
    }

    public static func android(_ name: String) -> String {
        name.replacingOccurrences(of: "_", with: " ")
    }

    public static func unique(_ title: String, id: String, titles: [String: String]) -> String {
        let matches = titles.keys.filter { titles[$0] == title }.sorted()
        guard matches.count > 1, let index = matches.firstIndex(of: id) else { return title }
        return "\(title) · #\(index + 1)"
    }
}
