import Foundation

enum PackageMetadata {
    static func cardComponents(header: String, members: [Substring]) -> [Substring] {
        let prefix = header.dropLast("Header.cap".count)
        return members.compactMap { path in
            guard path.hasPrefix(prefix), path.hasSuffix(".cap") else { return nil }
            let name = path.dropFirst(prefix.count)
            return name.contains("/") ? nil : name
        }
    }

    static func read(_ url: URL, members: [Substring], directory: ZIPInventory.Directory?) async throws -> ArtifactInspection.Group? {
        let ext = url.pathExtension.lowercased()
        let paths: [Substring]
        switch ext {
        case "cap", "zip":
            paths = members.filter { $0 == "javacard/Header.cap" || $0.hasSuffix("/javacard/Header.cap") }
        case "hap", "hsp":
            let manifest = members.contains("module.json") ? "module.json" : "config.json"
            paths = members.filter { $0 == manifest }
        case "jar", "war", "ear": paths = members.filter { $0 == "META-INF/MANIFEST.MF" }
        case "vsix": paths = members.filter { $0 == "extension/package.json" }
        case "whl": paths = members.filter { $0.hasSuffix(".dist-info/METADATA") && $0.filter { $0 == "/" }.count == 1 }
        case "nupkg": paths = members.filter { $0.lowercased().hasSuffix(".nuspec") && !$0.contains("/") }
        default: return nil
        }
        if paths.isEmpty && !["cap", "hap", "hsp"].contains(ext) { return nil }
        guard paths.count == 1, let first = paths.first else { throw CocoaError(.fileReadCorruptFile) }
        let path = String(first)
        let data = try await ZIPInventory.readMetadata(path, from: url, directory: directory)
        let rows: [String]
        switch ext {
        case "cap", "zip":
            var fields = try cardHeader(data)
            let components = cardComponents(header: path, members: members)
            fields.append("component_count = \(components.count)")
            rows = fields
        case "hap", "hsp": rows = try harmonyModule(data, legacy: path == "config.json")
        case "vsix":
            let json = try JSONSerialization.jsonObject(with: data) as? [String: Any]
            var fields: [String] = ["name", "publisher", "version", "displayName", "main", "browser"].compactMap { key in
                guard let value = json?[key] as? String else { return nil }
                return key + " = " + value
            }
            if let engine = (json?["engines"] as? [String: Any])?["vscode"] as? String {
                fields.append("engines.vscode = " + engine)
            }
            for key in ["extensionDependencies", "extensionPack"] {
                if let names = json?[key] as? [String] {
                    fields += names.map { key + " = " + $0 }
                }
            }
            if let dependencies = json?["dependencies"] as? [String: String] {
                for key in dependencies.keys.sorted() {
                    fields.append("dependencies." + key + " = " + dependencies[key, default: ""])
                }
            }
            rows = fields
        case "nupkg":
            let parser = XMLParser(data: data)
            let delegate = NuGetFields()
            parser.shouldResolveExternalEntities = false
            parser.externalEntityResolvingPolicy = .never
            parser.delegate = delegate
            guard parser.parse() else { throw CocoaError(.fileReadCorruptFile) }
            rows = delegate.rows
        default:
            guard let text = String(data: data, encoding: .utf8) else { throw CocoaError(.fileReadCorruptFile) }
            rows = headers(text, wheel: ext == "whl")
        }
        guard !rows.isEmpty else { throw CocoaError(.fileReadCorruptFile) }
        return .init(key: "packageMetadata", rows: [path] + rows)
    }

    /// Inspect only the base entry. A versioned JAR can select different bytecode at runtime.
    static func jarMainClass(_ url: URL, headers: [String], members: [Substring],
                             entries: [ZIPInventory.Entry]) async throws -> ArtifactInspection? {
        let names = headers.compactMap { line -> String? in
            guard let colon = line.firstIndex(of: ":"), line[..<colon].lowercased() == "main-class" else { return nil }
            return line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        }
        guard !names.isEmpty else { return nil }
        guard names.count == 1, let name = names.first, name.utf8.count <= 4090,
              !name.contains("/"), !name.split(separator: ".", omittingEmptySubsequences: false).contains("")
        else { throw CocoaError(.fileReadCorruptFile) }
        let internalName = name.replacingOccurrences(of: ".", with: "/")
        let path = internalName + ".class"
        guard let index = members.firstIndex(of: Substring(path)) else { return nil }
        guard members.lastIndex(of: Substring(path)) == index, entries.indices.contains(index),
              entries[index].matches(path) else { throw CocoaError(.fileReadCorruptFile) }
        try Task.checkCancellation()
        let data = try await entries[index].read(from: url, timeout: .seconds(5))
        var reader = JVMClass(data)
        return try reader.inspect(expectedName: internalName)
    }

    /// Only read siblings of the selected METADATA. Entry points are declarations, never imports.
    static func wheelFields(_ text: String, entryPoints: Bool) throws -> [String] {
        let invalid = CocoaError(.fileReadCorruptFile)
        if !entryPoints {
            let keys: Set<String> = ["wheel-version", "generator", "root-is-purelib", "build", "tag"]
            let rows = headers(text, keys: keys, wheel: true)
            guard !rows.isEmpty, rows.count <= 5000 else { throw invalid }
            return rows
        }
        var section = "", rows = [String]()
        for raw in text.split(whereSeparator: { $0.isNewline }) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.isEmpty || line.hasPrefix("#") || line.hasPrefix(";") { continue }
            if line.hasPrefix("["), line.hasSuffix("]") {
                section = line.dropFirst().dropLast().trimmingCharacters(in: .whitespaces)
                guard !section.isEmpty, section.utf8.count <= 256 else { throw invalid }
                continue
            }
            guard !section.isEmpty, let equal = line.firstIndex(of: "="), rows.count < 5000 else { throw invalid }
            let name = line[..<equal].trimmingCharacters(in: .whitespaces)
            let target = line[line.index(after: equal)...].trimmingCharacters(in: .whitespaces)
            guard !name.isEmpty, !target.isEmpty else { throw invalid }
            rows.append("[\(section)] \(name) = \(target)")
        }
        return rows
    }

    static func headers(_ text: String, wheel: Bool) -> [String] {
        let keys: Set<String> = wheel
            ? ["metadata-version", "name", "version", "requires-python", "requires-dist", "license-expression",
               "summary", "license", "license-file", "provides-extra"]
            : ["manifest-version", "main-class", "class-path", "implementation-title", "implementation-version",
               "automatic-module-name", "multi-release", "bundle-symbolicname", "bundle-version"]
        return headers(text, keys: keys, wheel: wheel)
    }

    private static func headers(_ text: String, keys: Set<String>, wheel: Bool) -> [String] {
        var rows = [String]()
        var selected = false
        for line in text.split(omittingEmptySubsequences: false, whereSeparator: { $0.isNewline }) {
            if line.isEmpty { break }
            if line.first == " " || line.first == "\t" {
                if selected { rows[rows.count - 1] += (wheel ? " " : "") + line.dropFirst() }
                continue
            }
            selected = line.firstIndex(of: ":").map { keys.contains(line[..<$0].lowercased()) } ?? false
            if selected { rows.append(String(line)) }
        }
        return rows
    }
}

private final class NuGetFields: NSObject, XMLParserDelegate {
    var rows = [String]()
    private var stack = [String]()
    private var value = ""

    func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?,
                qualifiedName: String?, attributes: [String: String]) {
        guard stack.count < 64 else { parser.abortParsing(); return }
        let dependencies = ["package", "metadata", "dependencies"]
        if name == "group", stack == dependencies {
            rows.append("targetFramework = " + (attributes["targetFramework"] ?? "*"))
        } else if name == "dependency", stack == dependencies || stack == dependencies + ["group"],
                  let id = attributes["id"] {
            let prefix = stack.count == 4 ? "  dependency = " : "dependency = "
            rows.append(prefix + id + (attributes["version"].map { " " + $0 } ?? ""))
        }
        stack.append(name)
        value = ""
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        if stack.count == 3 { value += string }
    }

    func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?) {
        if stack.count == 3, stack.starts(with: ["package", "metadata"]),
           ["id", "version", "authors", "title", "license"].contains(name) {
            rows.append(name + " = " + value.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        _ = stack.popLast()
    }
}

extension PackageMetadata {
    static func cardHeader(_ data: Data) throws -> [String] {
        let bytes = Array(data)
        guard bytes.count >= 13, bytes[0] == 1,
              Int(bytes[1]) * 256 + Int(bytes[2]) == bytes.count - 3,
              bytes[3..<7].elementsEqual([0xDE, 0xCA, 0xFF, 0xED]),
              (5...16).contains(bytes[12]), 13 + Int(bytes[12]) <= bytes.count else {
            throw CocoaError(.fileReadCorruptFile)
        }
        let aid = bytes.dropFirst(13).prefix(Int(bytes[12])).map { String(format: "%02X", $0) }.joined()
        var fields = ["CAP = \(bytes[8]).\(bytes[7])", "package = \(bytes[11]).\(bytes[10])",
                "flags = \(bytes[9])", "AID = " + aid]
        let end = 13 + Int(bytes[12])
        if end < bytes.count, bytes[end] > 0, end + 1 + Int(bytes[end]) == bytes.count,
           let name = String(bytes: bytes[(end + 1)...], encoding: .utf8) {
            fields.append("package_name = " + name)
        }
        return fields
    }

    static func cardApplets(_ data: Data) throws -> [String] {
        let bytes = Array(data)
        guard bytes.count >= 4, bytes[0] == 3,
              Int(bytes[1]) * 256 + Int(bytes[2]) == bytes.count - 3 else {
            throw CocoaError(.fileReadCorruptFile)
        }
        var cursor = 4
        var rows = [String]()
        for _ in 0..<bytes[3] {
            guard cursor < bytes.count, (5...16).contains(bytes[cursor]) else {
                throw CocoaError(.fileReadCorruptFile)
            }
            let end = cursor + 1 + Int(bytes[cursor])
            guard end + 2 <= bytes.count else { throw CocoaError(.fileReadCorruptFile) }
            let aid = bytes[(cursor + 1)..<end].map { String(format: "%02X", $0) }.joined()
            let offset = Int(bytes[end]) * 256 + Int(bytes[end + 1])
            rows.append("applet AID = \(aid) install_method_offset = \(offset)")
            cursor = end + 2
        }
        guard cursor == bytes.count else { throw CocoaError(.fileReadCorruptFile) }
        return rows
    }

    static func harmonyPaths(_ ext: String, members: [Substring]) -> [String] {
        let model = members.contains("module.json") ? "Stage" : members.contains("config.json") ? "FA" : "unknown"
        var rows = ["package = " + (ext == "app" ? "App Pack" : ext.uppercased()), "modelHint = " + model]
        var hints = Set<String>()
        for path in members.prefix(5000) where !path.hasSuffix("/") {
            let parts = path.split(separator: "/")
            guard let name = parts.last else { continue }
            if ext == "app", name.hasSuffix(".hap") || name.hasSuffix(".hsp") {
                rows.append("child = " + String(path))
            } else if path == "module.json" || path == "config.json" || path == "pack.info" {
                rows.append("manifest = " + String(path))
            } else if path.hasPrefix("resources/") || (parts.count >= 4 && parts[0] == "assets" && parts[2] == "resources") {
                rows.append("resource = " + String(path))
            } else if name.hasSuffix(".abc") {
                rows.append("arkBytecode = " + String(path))
                hints.insert("ark")
            } else if name.hasSuffix(".so") {
                rows.append("nativeLibrary = " + String(path))
                if name == "libflutter.so" { hints.insert("flutter") }
                if name == "libunity.so" { hints.insert("unity") }
                if name == "libreactnative.so" { hints.insert("react-native") }
            } else if name.hasSuffix(".js") {
                rows.append("javascript = " + String(path))
                hints.insert("javascript")
            }
        }
        return rows + hints.sorted().map { "runtimeHint = " + $0 }
    }

    static func harmonyModule(_ data: Data, legacy: Bool = false) throws -> [String] {
        struct Named: Decodable { let name: String }
        struct Legacy: Decodable {
            struct App: Decodable {
                struct Version: Decodable {
                    let name: String?
                    let code: Int?
                }
                let bundleName: String
                let version: Version?
            }
            struct Module: Decodable {
                struct Distro: Decodable {
                    let moduleName: String
                    let moduleType: String?
                }
                let distro: Distro
                let abilities: [Named]?
                let reqPermissions: [Named]?
            }
            let app: App
            let module: Module
        }
        struct Manifest: Decodable {
            struct App: Decodable {
                let bundleName: String
                let versionCode: Int?
                let versionName: String?
            }
            struct Module: Decodable {
                let name: String
                let type: String?
                let abilities: [Named]?
                let requestPermissions: [Named]?
            }
            let app: App
            let module: Module
        }
        let manifest: Manifest
        if legacy {
            let config = try JSONDecoder().decode(Legacy.self, from: data)
            let app = config.app, module = config.module
            manifest = Manifest(
                app: .init(bundleName: app.bundleName, versionCode: app.version?.code, versionName: app.version?.name),
                module: .init(name: module.distro.moduleName, type: module.distro.moduleType,
                              abilities: module.abilities, requestPermissions: module.reqPermissions)
            )
        } else {
            manifest = try JSONDecoder().decode(Manifest.self, from: data)
        }
        let app = manifest.app, module = manifest.module
        let abilities = module.abilities ?? [], permissions = module.requestPermissions ?? []
        guard !app.bundleName.isEmpty, !module.name.isEmpty, abilities.count + permissions.count <= 5000 else {
            throw CocoaError(.fileReadCorruptFile)
        }
        var rows = ["bundleName = " + app.bundleName, "module = " + module.name]
        if let version = app.versionName { rows.append("versionName = " + version) }
        if let code = app.versionCode { rows.append("versionCode = \(code)") }
        if let type = module.type { rows.append("type = " + type) }
        rows += abilities.map { "ability = " + $0.name }
        rows += permissions.map { "permission = " + $0.name }
        return rows
    }
}
