import Databases
import Foundation
import Synchronization
import MCPKit

/// One context of a kubeconfig, with what reaching its API server takes.
public struct KubeContext: Sendable, Hashable, Identifiable {
    public enum Credentials: Sendable, Hashable {
        case none
        case token(String)
        case tokenFile(String)
        /// A credential plugin, as kubectl runs it: its JSON answer holds the token.
        case exec(command: String, args: [String], env: [String: String])
        /// A client certificate and its key, PEM.
        case clientCertificate(certificate: Data, key: Data)
    }

    public let name: String
    public let cluster: String
    public let server: URL
    public let namespace: String?
    /// The cluster's certificate authorities, DER, from the kubeconfig.
    public let authorities: [Data]
    public let insecure: Bool
    public let serverName: String?
    public let credentials: Credentials

    public var id: String { name }

    /// A context whose name or cluster says production: opened as any other, read only until changes are allowed,
    /// and Allow Changes says so.
    public var looksLikeProduction: Bool {
        [name, cluster].contains(where: Self.namesProduction)
    }

    /// "prod" in the name, but not as preprod or nonprod: a preprod cluster added to a project vanished from its
    /// Kubernetes page, taken for production (the user, 2026-12-14).
    public static func namesProduction(_ text: String) -> Bool {
        let lower = text.lowercased()
        var rest = lower.startIndex..<lower.endIndex
        while let found = lower.range(of: "prod", range: rest) {
            let before = lower[..<found.lowerBound]
            let qualified = ["pre", "non"].contains { word in [word, word + "-", word + "_", word + "."].contains { before.hasSuffix($0) } }
            if !qualified { return true }
            rest = found.upperBound..<lower.endIndex
        }
        return false
    }
}

public enum KubeConfig {
    public struct Failure: Error, LocalizedError, Sendable {
        public let message: String
        public var errorDescription: String? { message }
    }

    /// The contexts of the kubeconfig — `path`, or KUBECONFIG and ~/.kube/config as kubectl takes them — read by
    /// AI Studio itself as kubectl would, with its secrets, which stay in memory.
    public static func load(path: String? = nil) async throws -> (contexts: [KubeContext], current: String?) {
        let paths = KubeConfigFile.paths(path)
        let data = try await Task.detached { try JSONSerialization.data(withJSONObject: KubeConfigFile.load(paths)) }.value
        return try parse(data)
    }

    /// kubectl's JSON view of a kubeconfig.
    public static func parse(_ data: Data) throws -> (contexts: [KubeContext], current: String?) {
        struct File: Decodable {
            struct Named<T: Decodable>: Decodable { let name: String; let value: T?
                enum CodingKeys: String, CodingKey { case name, cluster, user, context }
                init(from decoder: any Decoder) throws {
                    let c = try decoder.container(keyedBy: CodingKeys.self)
                    name = try c.decode(String.self, forKey: .name)
                    value = try c.decodeIfPresent(T.self, forKey: .cluster) ?? c.decodeIfPresent(T.self, forKey: .user) ?? c.decodeIfPresent(T.self, forKey: .context)
                }
            }
            struct Cluster: Decodable {
                let server: String?
                let authorityData: String?
                let authority: String?
                let insecure: Bool?
                let serverName: String?
                enum CodingKeys: String, CodingKey {
                    case server, authorityData = "certificate-authority-data", authority = "certificate-authority"
                    case insecure = "insecure-skip-tls-verify", serverName = "tls-server-name"
                }
            }
            struct User: Decodable {
                struct Exec: Decodable {
                    struct Variable: Decodable { let name: String; let value: String }
                    let command: String
                    let args: [String]?
                    let env: [Variable]?
                }
                let token: String?
                let tokenFile: String?
                let certificateData: String?
                let certificate: String?
                let keyData: String?
                let key: String?
                let exec: Exec?
                enum CodingKeys: String, CodingKey {
                    case token, tokenFile, exec, certificateData = "client-certificate-data", certificate = "client-certificate"
                    case keyData = "client-key-data", key = "client-key"
                }
            }
            struct Context: Decodable { let cluster: String; let user: String?; let namespace: String? }
            let clusters: [Named<Cluster>]?
            let users: [Named<User>]?
            let contexts: [Named<Context>]?
            let current: String?
            enum CodingKeys: String, CodingKey { case clusters, users, contexts, current = "current-context" }
        }
        let file: File
        do {
            file = try JSONDecoder().decode(File.self, from: data)
        } catch {
            throw Failure(message: "The kubeconfig wasn't understood: \(error.localizedDescription)")
        }
        let clusters = Dictionary((file.clusters ?? []).map { ($0.name, $0.value) }, uniquingKeysWith: { first, _ in first })
        let users = Dictionary((file.users ?? []).map { ($0.name, $0.value) }, uniquingKeysWith: { first, _ in first })
        let contexts: [KubeContext] = (file.contexts ?? []).compactMap { named in
            guard let context = named.value, let cluster = clusters[context.cluster] ?? nil,
                  let address = cluster.server, let server = URL(string: address) else { return nil }
            var authorities: [Data] = []
            if let encoded = cluster.authorityData, let pem = Data(base64Encoded: encoded) {
                authorities = certificates(inPEM: pem)
            } else if let path = cluster.authority, let pem = FileManager.default.contents(atPath: (path as NSString).expandingTildeInPath) {
                authorities = certificates(inPEM: pem)
            }
            let user = context.user.flatMap { users[$0] ?? nil }
            let credentials: KubeContext.Credentials =
                if let token = user?.token, !token.isEmpty { .token(token) }
                else if let file = user?.tokenFile { .tokenFile(file) }
                else if let exec = user?.exec { .exec(command: exec.command, args: exec.args ?? [], env: Dictionary((exec.env ?? []).map { ($0.name, $0.value) }, uniquingKeysWith: { _, last in last })) }
                else if let user, user.certificateData != nil || user.certificate != nil {
                    .clientCertificate(certificate: pem(user.certificateData, user.certificate), key: pem(user.keyData, user.key))
                }
                else { .none }
            return KubeContext(name: named.name, cluster: context.cluster, server: server, namespace: context.namespace,
                               authorities: authorities, insecure: cluster.insecure ?? false, serverName: cluster.serverName, credentials: credentials)
        }
        return (contexts, file.current)
    }

    /// PEM given inline as base64 (`…-data`) or as a file's path; empty when neither can be read.
    static func pem(_ data: String?, _ path: String?) -> Data {
        if let data, let decoded = Data(base64Encoded: data) { return decoded }
        if let path, let contents = FileManager.default.contents(atPath: (path as NSString).expandingTildeInPath) { return contents }
        return Data()
    }

    /// The DER of each certificate in PEM text; DER itself when it isn't PEM.
    static func certificates(inPEM data: Data) -> [Data] {
        let text = String(decoding: data, as: UTF8.self)
        guard text.contains("-----BEGIN") else { return [data] }
        var found: [Data] = []
        var body: String?
        for line in text.split(whereSeparator: \.isNewline) {
            if line.hasPrefix("-----BEGIN CERTIFICATE") {
                body = ""
            } else if line.hasPrefix("-----END"), let collected = body {
                if let der = Data(base64Encoded: collected) { found.append(der) }
                body = nil
            } else if body != nil {
                body! += line.trimmingCharacters(in: .whitespaces)
            }
        }
        return found
    }

    /// Runs a credential command for its answer, given `limit` to give it: one waiting for a sign-in or a network
    /// that isn't there would otherwise keep the cluster "Connecting…" for good.
    static func run(_ arguments: [String], environment: [String: String], limit: Duration = .seconds(30)) async throws -> Data {
        try await Task.detached {
            let process = Process()
            process.executableURL = URL(filePath: "/usr/bin/env")
            process.arguments = arguments
            process.environment = environment
            let output = Pipe()
            let errors = Pipe()
            process.standardOutput = output
            process.standardError = errors
            process.standardInput = FileHandle.nullDevice
            let ended: @Sendable () async -> Int32
            do {
                ended = try ProcessExit.launch(process)
            } catch {
                throw Failure(message: "\(arguments[0]) couldn't start: \(error.localizedDescription)")
            }
            let timedOut = Mutex(false)
            let watchdog = Task.detached {
                try await Task.sleep(for: limit)
                if process.isRunning {
                    timedOut.withLock { $0 = true }
                    process.terminate()
                }
            }
            defer { watchdog.cancel() }
            // Read while it writes, so a big answer doesn't fill the pipe and stall it.
            async let said = Task.detached { errors.fileHandleForReading.readDataToEndOfFile() }.value
            let data = output.fileHandleForReading.readDataToEndOfFile()
            let complaint = await said
            let status = await ended()
            if timedOut.withLock({ $0 }) {
                throw Failure(message: "\(arguments[0]) didn't answer in \(limit.components.seconds) s: it may be waiting for a sign-in, a VPN or the network.")
            }
            guard status == 0 else {
                let message = String(decoding: complaint, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
                throw Failure(message: message.isEmpty ? "\(arguments[0]) failed (\(status))." : message)
            }
            return data
        }.value
    }
}
