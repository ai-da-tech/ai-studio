import Foundation
import Store
import Updates

/// The remote Mac accepts a single operation through an SSH session. No management server listens on the network.
public enum ModelHostRequest: Codable, Sendable {
    case status
    case install(build: String)
    case restore
    case serve(model: String, adapter: String?, context: Int, port: Int)
    case train(model: String, train: String, validation: String)

    public func encoded() throws -> Data {
        let data = try JSONEncoder().encode(self)
        guard data.count <= Self.limit else { throw CocoaError(.fileReadTooLarge) }
        return data
    }

    static let limit = 96 << 20

    public static func receive(_ argument: String?) async throws -> String {
        let data: Data
        if let argument {
            guard argument.utf8.count <= 24576, let decoded = Data(base64Encoded: argument) else {
                throw CocoaError(.fileReadCorruptFile)
            }
            data = decoded
        } else {
            var buffer = Data()
            while let chunk = try FileHandle.standardInput.read(upToCount: 65536), !chunk.isEmpty {
                guard buffer.count + chunk.count <= limit else { throw CocoaError(.fileReadTooLarge) }
                buffer.append(chunk)
            }
            data = buffer
        }
        let request = try JSONDecoder().decode(Self.self, from: data)
        if let _ = argument {
            guard case .serve = request else { throw CocoaError(.fileReadCorruptFile) }
        } else if case .serve = request { throw CocoaError(.fileReadCorruptFile) }
        return try await request.execute()
    }

    static func localGGUF(_ path: String) throws -> URL {
        guard path.hasPrefix("/"), path.lowercased().hasSuffix(".gguf"),
              !path.utf8.contains(0), !path.contains(where: \.isNewline) else { throw CocoaError(.fileReadInvalidFileName) }
        let url = URL(filePath: path)
        guard try url.resolvingSymlinksInPath().resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else {
            throw CocoaError(.fileReadNoSuchFile)
        }
        return url
    }

    func execute() async throws -> String {
        let tool = LlamaInstaller.tool()
        switch self {
        case .status:
            let home = FileManager.default.homeDirectoryForCurrentUser
            let free = try home.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]).volumeAvailableCapacityForImportantUsage
            let ram = ByteCountFormatter.string(fromByteCount: Int64(ProcessInfo.processInfo.physicalMemory), countStyle: .memory)
            let disk = free.map { ByteCountFormatter.string(fromByteCount: $0, countStyle: .file) } ?? "—"
            return "RAM \(ram) · \(String(localized: "Available disk space")) \(disk)\nllama.cpp \(tool.installed()?.tag ?? "—") · ↩ \(tool.previous()?.tag ?? "—")"
        case .install(let build):
            #if arch(arm64)
            let archive = try await EngineArchive.download(build: build)
            return try await tool.install(archive.release, verifyAndKeepPrevious: true, transport: archive.localTransport).tag
            #else
            throw EngineError(String(localized: "Installation requires a remote Mac with Apple silicon."))
            #endif
        case .restore:
            guard let prior = tool.previous() else { throw CocoaError(.fileReadNoSuchFile) }
            try tool.restore(prior)
            return prior.tag
        case let .serve(model, adapter, context, port):
            guard ModelResources.contexts.contains(context), (1024...65535).contains(port),
                  let installed = tool.installed() else { throw CocoaError(.fileReadCorruptFile) }
            let url = try Self.localGGUF(model)
            var settings = EngineSettings(model: url.path, contextLength: context)
            settings.adapter = nil
            if let adapter {
                let file = try Self.localGGUF(adapter)
                try GGUFAdapter.validate(file, model: model)
                settings.adapter = file.path
                try await AdapterTraining.verifyBinding(settings)
            }
            let args = [installed.executable.path] + LocalEngine.llamaArguments(for: settings, port: port)
            let argv = args.map { strdup($0) } + [nil]
            defer { argv.forEach { free($0) } }
            guard !argv.dropLast().contains(where: { $0 == nil }) else { throw CocoaError(.fileReadUnknown) }
            // A Swift worker may block termination signals. The replacement process
            // must receive the SSH terminal hangup and ordinary shutdown requests.
            var mask = sigset_t()
            sigemptyset(&mask)
            for number in [SIGHUP, SIGTERM, SIGINT] { signal(number, SIG_DFL) }
            guard pthread_sigmask(SIG_SETMASK, &mask, nil) == 0 else { throw POSIXError(.EINVAL) }
            _ = execv(installed.executable.path, argv)
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        case let .train(model, train, validation):
            let url = try Self.localGGUF(model)
            let folder = LocalEngine.modelsFolder.appending(path: "trained-adapters")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let training = AdapterTraining(model: url, iterations: 100, rank: 8)
            let result = try await training.run(train: train, validation: validation, in: folder) { _ in }
            return result.path
        }
    }
}
