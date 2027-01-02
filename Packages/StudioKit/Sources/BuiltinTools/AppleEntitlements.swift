import Foundation

/// Signed entitlements from a Mach-O code signature (thin or universal), and CarPlay detection from
/// entitlement keys and Info.plist scene roles. The signature itself is not verified.
enum AppleEntitlements {
    /// The XML entitlements blob of the first slice that carries one; nil when unsigned or unreadable.
    static func signed(_ data: Data) -> [String: Any]? {
        func be(_ at: Int) -> Int {
            guard at >= 0, at + 4 <= data.count else { return -1 }
            return data[(data.startIndex + at)..<(data.startIndex + at + 4)].reduce(0) { $0 << 8 | Int($1) }
        }
        func le(_ at: Int) -> Int {
            guard at >= 0, at + 4 <= data.count else { return -1 }
            return data[(data.startIndex + at)..<(data.startIndex + at + 4)].reversed().reduce(0) { $0 << 8 | Int($1) }
        }
        var slices = [Int]()
        switch be(0) {
        case 0xcafe_babe, 0xcafe_babf:
            let wide = be(0) == 0xcafe_babf, count = be(4)
            guard count > 0, count <= 32 else { return nil }
            for index in 0..<count {
                let entry = 8 + index * (wide ? 32 : 20)
                slices.append(wide ? be(entry + 12) : be(entry + 8))  // 64-bit offsets keep the low word here for slices < 4 GiB.
            }
        default:
            slices = [0]
        }
        for slice in slices where slice >= 0 {
            let magic = le(slice)
            guard magic == 0xfeed_facf || magic == 0xfeed_face else { continue }
            var command = slice + (magic == 0xfeed_facf ? 32 : 28)
            let count = le(slice + 16)
            for _ in 0..<max(0, min(count, 4096)) {
                let kind = le(command), size = le(command + 4)
                guard size >= 8 else { break }
                if kind == 0x1d {
                    let blob = slice + le(command + 8)
                    guard be(blob) == 0xfade_0cc0 else { break }
                    for index in 0..<max(0, min(be(blob + 8), 64)) {
                        let type = be(blob + 12 + index * 8), offset = be(blob + 16 + index * 8)
                        guard type == 5, be(blob + offset) == 0xfade_7171 else { continue }
                        let length = be(blob + offset + 4)
                        guard length > 8, blob + offset + length <= data.count else { return nil }
                        let xml = data[(data.startIndex + blob + offset + 8)..<(data.startIndex + blob + offset + length)]
                        return try? PropertyListSerialization.propertyList(from: xml, format: nil) as? [String: Any]
                    }
                    break
                }
                command += size
            }
        }
        return nil
    }

    /// "key = json" rows, sorted, with values kept within a byte budget.
    static func rows(_ entitlements: [String: Any]) -> [String] {
        var budget = 256 << 10
        return entitlements.keys.sorted().compactMap { key in
            guard let value = entitlements[key],
                  let json = try? JSONSerialization.data(withJSONObject: value, options: [.fragmentsAllowed, .sortedKeys, .withoutEscapingSlashes]),
                  json.count <= budget else { return "\(key) = notShown" }
            budget -= json.count
            return "\(key) = \(String(decoding: json, as: UTF8.self))"
        }
    }

    /// CarPlay evidence: template scene roles with their delegate classes, and com.apple.developer.carplay-* keys.
    static func carPlay(info: [String: Any], entitlements: [String: Any]?) -> [String] {
        var rows = [String]()
        let manifest = info["UIApplicationSceneManifest"] as? [String: Any]
        let configurations = manifest?["UISceneConfigurations"] as? [String: Any] ?? [:]
        for role in configurations.keys.sorted() where role.hasPrefix("CPTemplateApplication") {
            let scenes = configurations[role] as? [[String: Any]] ?? []
            let delegates = scenes.compactMap { $0["UISceneDelegateClassName"] as? String }
            rows.append("scene \(role)" + (delegates.isEmpty ? "" : " delegate=" + delegates.joined(separator: ",")))
        }
        for key in (entitlements ?? [:]).keys.sorted() where key.hasPrefix("com.apple.developer.carplay") {
            rows.append("entitlement \(key)")
        }
        return rows
    }
}
