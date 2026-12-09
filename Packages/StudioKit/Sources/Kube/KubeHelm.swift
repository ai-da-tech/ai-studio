import Compression
import Databases
import Foundation
import MCPKit

/// A Helm release, as Helm keeps it in the cluster: a Secret `sh.helm.release.v1.<name>.v<revision>` per revision,
/// labelled owner=helm, whose `release` is base64 of gzipped JSON. Read straight from there, without helm; rolling
/// back and uninstalling are left to helm itself.
public struct KubeHelmRelease: Sendable, Identifiable, Equatable {
    public let name: String
    public let namespace: String
    public let revision: Int
    /// deployed, failed, pending-install, pending-upgrade, pending-rollback, superseded, uninstalling…
    public let status: String
    public let chart: String
    public let chartVersion: String
    public let appVersion: String
    public let updated: Date?
    public let description: String
    public let notes: String
    /// The values given at install or upgrade, and the chart's own.
    public let values: JSONNode
    public let defaults: JSONNode
    public let manifest: String

    public var id: String { "\(namespace)/\(name)" }

    /// The release a Secret holds; nil when it holds none.
    public static func decode(_ secret: JSONNode) -> KubeHelmRelease? {
        guard let stored = secret.at("data", "release")?.string, let outer = Data(base64Encoded: stored),
              let inner = Data(base64Encoded: outer),
              let release = JSONNode.parse(String(decoding: gunzip(inner) ?? inner, as: UTF8.self)), let name = release["name"]?.string else { return nil }
        let info = release["info"]
        let metadata = release.at("chart", "metadata")
        let stamp = info?["last_deployed"]?.string ?? info?["first_deployed"]?.string
        return KubeHelmRelease(
            name: name, namespace: release["namespace"]?.string ?? secret.at("metadata", "namespace")?.string ?? "",
            revision: release["version"]?.int ?? 0, status: info?["status"]?.string ?? "unknown",
            chart: metadata?["name"]?.string ?? "", chartVersion: metadata?["version"]?.string ?? "",
            appVersion: metadata?["appVersion"]?.string ?? "", updated: stamp.flatMap(KubeHelmRelease.date),
            description: info?["description"]?.string ?? "", notes: info?["notes"]?.string ?? "",
            values: release["config"] ?? .object([]), defaults: release.at("chart", "values") ?? .object([]),
            manifest: release["manifest"]?.string ?? "")
    }

    /// Helm's times carry nanoseconds, which ISO 8601 parsing refuses: they're cut to milliseconds.
    static func date(_ text: String) -> Date? {
        if let date = try? Date(text, strategy: .iso8601) { return date }
        let trimmed = text.replacing(/\.(\d{3})\d*/) { ".\($0.1)" }
        return try? Date(trimmed, strategy: Date.ISO8601FormatStyle(includingFractionalSeconds: true))
    }

    /// The values the release runs with: the chart's, with those given laid over them, as Helm coalesces them.
    public var allValues: JSONNode { Self.merge(defaults, values) }

    static func merge(_ base: JSONNode, _ over: JSONNode) -> JSONNode {
        guard case .object(var fields) = base, case .object(let given) = over else { return over }
        for field in given {
            if let index = fields.firstIndex(where: { $0.key == field.key }) {
                // null deletes a default key, as in Helm.
                if field.value == .null { fields.remove(at: index) } else { fields[index] = .init(key: field.key, value: merge(fields[index].value, field.value)) }
            } else if field.value != .null {
                fields.append(field)
            }
        }
        return .object(fields)
    }

    /// gzip's member: its header skipped, the DEFLATE stream inflated by Compression.
    static func gunzip(_ data: Data) -> Data? {
        let bytes = [UInt8](data)
        guard bytes.count > 18, bytes[0] == 0x1f, bytes[1] == 0x8b, bytes[2] == 8 else { return nil }
        let flags = bytes[3]
        var at = 10
        if flags & 4 != 0 { at += 2 + Int(bytes[at]) + Int(bytes[at + 1]) << 8 }
        if flags & 8 != 0 { while at < bytes.count, bytes[at] != 0 { at += 1 }; at += 1 }
        if flags & 16 != 0 { while at < bytes.count, bytes[at] != 0 { at += 1 }; at += 1 }
        if flags & 2 != 0 { at += 2 }
        guard at < bytes.count - 8 else { return nil }
        let size = Int(bytes[bytes.count - 4]) | Int(bytes[bytes.count - 3]) << 8 | Int(bytes[bytes.count - 2]) << 16 | Int(bytes[bytes.count - 1]) << 24
        let deflated = Array(bytes[at..<(bytes.count - 8)])
        var capacity = max(size, deflated.count * 4, 1024)
        while capacity <= 1 << 30 {
            var output = [UInt8](repeating: 0, count: capacity)
            let written = compression_decode_buffer(&output, capacity, deflated, deflated.count, nil, COMPRESSION_ZLIB)
            if written > 0, written < capacity { return Data(output[..<written]) }
            capacity *= 4
        }
        return nil
    }
}

extension KubeClient {
    /// Each release's newest revision that isn't superseded, in `namespace` or all.
    public func helmReleases(namespace: String?) async throws -> [KubeHelmRelease] {
        let list = try await get(KubeKind.secrets.path(namespace: namespace), query: ["labelSelector": "owner=helm,status!=superseded"])
        var newest: [String: KubeHelmRelease] = [:]
        for release in list["items"]?.items.compactMap(KubeHelmRelease.decode) ?? [] where (newest[release.id]?.revision ?? -1) < release.revision {
            newest[release.id] = release
        }
        return newest.values.sorted { ($0.namespace, $0.name) < ($1.namespace, $1.name) }
    }

    /// Every revision Helm still keeps of a release, newest first.
    public func helmHistory(_ name: String, namespace: String) async throws -> [KubeHelmRelease] {
        let list = try await get(KubeKind.secrets.path(namespace: namespace), query: ["labelSelector": "owner=helm,name=\(name)"])
        return (list["items"]?.items.compactMap(KubeHelmRelease.decode) ?? []).sorted { $0.revision > $1.revision }
    }
}

/// helm run for what changes a release, against the cluster's kubeconfig and context.
public enum KubeHelmCommand {
    public static func find(path: String = MCPConnection.toolPath) -> String? {
        path.split(separator: ":").map { "\($0)/helm" }.first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    public static func rollback(_ release: KubeHelmRelease, to revision: Int) -> [String] {
        ["rollback", release.name, String(revision), "--namespace", release.namespace, "--wait", "--timeout", "5m"]
    }

    public static func uninstall(_ release: KubeHelmRelease) -> [String] {
        ["uninstall", release.name, "--namespace", release.namespace]
    }

    /// helm with `arguments`, for `context` of `kubeconfig` (KUBECONFIG's, else ~/.kube/config): its output, or
    /// what it said when it failed.
    public static func run(_ arguments: [String], context: String, kubeconfig: String?) async throws -> String {
        guard let helm = find() else { throw KubeClient.Failure(message: String(localized: "helm isn't installed. Install it with: brew install helm"), status: nil) }
        var environment = ProcessInfo.processInfo.environment
        environment["PATH"] = MCPConnection.toolPath
        if let kubeconfig, !kubeconfig.isEmpty {
            environment["KUBECONFIG"] = kubeconfig.split(separator: ":").map { ($0 as NSString).expandingTildeInPath }.joined(separator: ":")
        }
        let process = Process()
        process.executableURL = URL(filePath: helm)
        process.arguments = arguments + ["--kube-context", context]
        process.environment = environment
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        return try await withCheckedThrowingContinuation { continuation in
            process.terminationHandler = { process in
                let text = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
                if process.terminationStatus == 0 {
                    continuation.resume(returning: text)
                } else {
                    continuation.resume(throwing: KubeClient.Failure(message: text.isEmpty ? "helm: exit \(process.terminationStatus)" : text, status: nil))
                }
            }
            do { try process.run() } catch { continuation.resume(throwing: error) }
        }
    }
}

/// JSON values written as YAML, for a release's values: plain where YAML reads it back as the same string,
/// quoted where it wouldn't (numbers, booleans, null, special characters), blocks for text with line breaks.
public enum KubeYAMLWriter {
    public static func yaml(_ node: JSONNode) -> String {
        var lines: [String] = []
        write(node, indent: 0, into: &lines)
        return lines.joined(separator: "\n")
    }

    static func write(_ node: JSONNode, indent: Int, into lines: inout [String]) {
        let pad = String(repeating: " ", count: indent)
        switch node {
        case .object(let fields) where fields.isEmpty:
            lines.append(pad + "{}")
        case .object(let fields):
            for field in fields { entry(pad + key(field.key) + ":", field.value, indent: indent, into: &lines) }
        case .array(let items) where items.isEmpty:
            lines.append(pad + "[]")
        case .array(let items):
            for item in items { entry(pad + "-", item, indent: indent, into: &lines, isItem: true) }
        default:
            lines.append(pad + scalar(node, indent: indent))
        }
    }

    static func entry(_ head: String, _ value: JSONNode, indent: Int, into lines: inout [String], isItem: Bool = false) {
        switch value {
        case .object(let fields) where !fields.isEmpty:
            if isItem {
                // `- key: value`, the rest of the map under the first key.
                var nested: [String] = []
                write(value, indent: indent + 2, into: &nested)
                lines.append(head + " " + nested[0].dropFirst(indent + 2))
                lines.append(contentsOf: nested.dropFirst())
            } else {
                lines.append(head)
                write(value, indent: indent + 2, into: &lines)
            }
        case .array(let items) where !items.isEmpty:
            lines.append(head)
            write(value, indent: isItem ? indent + 2 : indent, into: &lines)
        default:
            lines.append(head + " " + scalar(value, indent: indent + 2))
        }
    }

    static func scalar(_ node: JSONNode, indent: Int) -> String {
        switch node {
        case .string(let text):
            if text.contains("\n") {
                let pad = String(repeating: " ", count: indent)
                let body = text.hasSuffix("\n") ? String(text.dropLast()) : text
                return (text.hasSuffix("\n") ? "|" : "|-") + body.split(separator: "\n", omittingEmptySubsequences: false).map { "\n" + ($0.isEmpty ? "" : pad + $0) }.joined()
            }
            return plain(text) ? text : quoted(text)
        case .number(let raw): return raw
        case .bool(let value): return value ? "true" : "false"
        case .null: return "null"
        case .object: return "{}"
        case .array: return "[]"
        }
    }

    static func key(_ text: String) -> String { plain(text) ? text : quoted(text) }

    static func quoted(_ text: String) -> String { JSONNode.string(text).json }

    /// Whether YAML reads `text` unquoted as this same string.
    static func plain(_ text: String) -> Bool {
        guard !text.isEmpty, text.trimmingCharacters(in: .whitespaces) == text else { return false }
        let reserved: Set<String> = ["true", "false", "yes", "no", "on", "off", "null", "~", "y", "n"]
        if reserved.contains(text.lowercased()) || Double(text) != nil || text.hasPrefix("0x") || text.hasPrefix("0o") { return false }
        if let first = text.first, "-?:,[]{}#&*!|>'\"%@`".contains(first) { return false }
        if text.contains(": ") || text.contains(" #") || text.hasSuffix(":") { return false }
        return !text.unicodeScalars.contains { $0.value < 0x20 }
    }
}
