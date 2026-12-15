import Environments
import Foundation
import Network
import Running

/// A Flutter web app debugged in a sandbox or container, which has no browser to show it in. Flutter there gets a
/// stand-in for Chrome; a relay over the host's own channel (`sbx exec`, `container exec`) carries what passes
/// between the two sides, port for port:
///
/// - **Chrome on this Mac**: the stand-in asks for Chrome here — a fresh profile, never the user's — and the
///   relay brings its DevTools port into the host for Flutter and the app's port out to this Mac. Breakpoints,
///   hot reload and the app's window are all the real ones.
/// - **Chromium on the host**: the browser runs there without a window and is the one debugged; the app's port
///   comes out to this Mac too and opens in its browser, to look at.
///
/// The ports keep their numbers on both sides, so the addresses Flutter and Chrome hand each other hold.
public final class BrowserBridge: @unchecked Sendable {
    public enum Mode: Sendable, Equatable {
        /// Chrome on this Mac.
        case macChrome
        /// The host's own Chromium, at this path.
        case inside(chromium: String)
    }

    /// The device ids that mean the bridge: Flutter's own `chrome` (which a sandbox doesn't have) and AI Studio's two.
    public static let macChromeDevice = FlutterDevices.macChromeDevice
    public static let insideChromiumDevice = FlutterDevices.hostChromiumDevice
    /// Where the Chromium kit puts its browser.
    public static let kitChromium = "/usr/local/lib/ai-studio/chromium/chrome"

    /// The mode for a configuration debugged on another host, or nil when it doesn't need one.
    public static func mode(for configuration: DebugConfiguration) -> Mode? {
        guard configuration.type == "dart", configuration.request == "launch",
              let device = configuration.arguments["deviceId"]?.stringValue else { return nil }
        switch device {
        case "chrome", macChromeDevice: return .macChrome
        case insideChromiumDevice: return .inside(chromium: kitChromium)
        default: return nil
        }
    }

    /// The stand-in for Chrome on the host, for `CHROME_EXECUTABLE`.
    public let wrapper: String
    private let process: Process
    private let input: FileHandle
    private let queue = DispatchQueue(label: "ai-studio.browser-bridge")
    private let mode: Mode
    private var buffer = Data()
    private var connections: [UInt32: NWConnection] = [:]
    private var waiting: [UInt32: [Data]] = [:]
    private var listeners: [NWListener] = []
    private var browser: Process?
    private var profile: URL?
    private var nextID: UInt32 = 0x8000_0000
    private var hello: CheckedContinuation<Int, any Error>?
    private var stopped = false
    private var output: FileHandle?
    /// What Chrome on this Mac said while starting, and whether Flutter's stand-in has its answer.
    private var said = ""
    private var answered = true

    private init(process: Process, input: FileHandle, mode: Mode, wrapper: String) {
        self.process = process
        self.input = input
        self.mode = mode
        self.wrapper = wrapper
    }

    /// Puts the relay and the stand-in on `host` and starts the relay.
    public static func start(on host: any ProjectHost, mode: Mode) async throws -> BrowserBridge {
        let home = try await host.run("printf %s \"$HOME\"", in: "/", timeout: .seconds(30)).output.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !home.isEmpty else { throw DAPError(String(localized: "The browser bridge couldn’t find the home folder there.")) }
        let folder = "\(home)/.cache/ai-studio/browser-bridge"
        try await host.write(Data(BrowserBridgeScripts.relay.utf8), to: "\(folder)/relay.dart")
        try await host.write(Data(BrowserBridgeScripts.chrome.utf8), to: "\(folder)/chrome.dart")
        if case .inside(let chromium) = mode {
            let probe = try await host.run("test -x \(quote(chromium))", in: "/", timeout: .seconds(20))
            guard probe.status == 0 else {
                throw DAPError(String(localized: "There is no Chromium there: recreate the sandbox so it gets AI Studio’s Chromium kit, or debug in Chrome on this Mac."))
            }
        }
        let launch = host.launch("dart \(quote("\(folder)/relay.dart"))", in: "/")
        let process = Process()
        process.executableURL = URL(filePath: launch.executable)
        process.arguments = launch.arguments
        process.environment = ProcessInfo.processInfo.environment.merging(launch.environment) { $1 }
        if let directory = launch.directory { process.currentDirectoryURL = URL(filePath: directory) }
        let stdin = Pipe(), stdout = Pipe()
        process.standardInput = stdin
        process.standardOutput = stdout
        process.standardError = FileHandle.nullDevice
        let wrapper = "\(folder)/chrome-\(UUID().uuidString.prefix(8).lowercased())"
        let bridge = BrowserBridge(process: process, input: stdin.fileHandleForWriting, mode: mode, wrapper: wrapper)
        // Both let go of the bridge in stop().
        stdout.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            bridge.queue.async { bridge.received(data) }
        }
        bridge.output = stdout.fileHandleForReading
        process.terminationHandler = { _ in
            bridge.queue.async {
                bridge.hello?.resume(throwing: DAPError(String(localized: "The browser bridge stopped at once; is Dart there?")))
                bridge.hello = nil
            }
        }
        try process.run()
        let control = try await withThrowingTaskGroup(of: Int.self) { group in
            group.addTask { try await withCheckedThrowingContinuation { continuation in bridge.queue.async { bridge.hello = continuation } } }
            group.addTask {
                try await Task.sleep(for: .seconds(120))
                throw DAPError(String(localized: "The browser bridge didn’t start in two minutes."))
            }
            defer { group.cancelAll() }
            return try await group.next()!
        }
        var line = "exec dart \(quote("\(folder)/chrome.dart")) \(control)"
        if case .inside(let chromium) = mode { line += " \(quote("--inside=\(chromium)"))" }
        try await host.write(Data("#!/bin/sh\n\(line) \"$@\"\n".utf8), to: wrapper)
        _ = try await host.run("chmod +x \(quote(wrapper))", in: "/", timeout: .seconds(20))
        return bridge
    }

    /// Closes Chrome, the forwarded ports and the relay.
    public func stop() {
        queue.sync {
            guard !stopped else { return }
            stopped = true
            closeBrowser()
            for connection in connections.values { connection.cancel() }
            connections = [:]
            try? input.close()
            output?.readabilityHandler = nil
            if process.isRunning { process.terminate() }
            process.terminationHandler = nil
        }
    }

    // MARK: Frames

    private func send(_ kind: UInt8, _ id: UInt32, _ payload: Data = Data()) {
        // On the queue, as stop is: a closed handle written to raises an exception no `try?` takes.
        guard !stopped else { return }
        var frame = Data([kind])
        withUnsafeBytes(of: id.bigEndian) { frame.append(contentsOf: $0) }
        withUnsafeBytes(of: UInt32(payload.count).bigEndian) { frame.append(contentsOf: $0) }
        frame.append(payload)
        try? input.write(contentsOf: frame)
    }

    private func received(_ data: Data) {
        buffer.append(data)
        while buffer.count >= 9 {
            let bytes = [UInt8](buffer.prefix(9))
            let id = bytes[1...4].reduce(UInt32(0)) { $0 << 8 | UInt32($1) }
            let length = Int(bytes[5...8].reduce(UInt32(0)) { $0 << 8 | UInt32($1) })
            guard buffer.count >= 9 + length else { return }
            let payload = Data(buffer.dropFirst(9).prefix(length))
            buffer = Data(buffer.dropFirst(9 + length))
            handle(bytes[0], id, payload)
        }
    }

    private func handle(_ kind: UInt8, _ id: UInt32, _ payload: Data) {
        let text = String(decoding: payload, as: UTF8.self)
        switch kind {
        case 0x48: // H
            hello?.resume(returning: Int(text) ?? 0)
            hello = nil
        case 0x4C: // L
            launch(id, request: payload)
        case 0x58: // X
            closeBrowser()
        case 0x4F: // O: the host's side connected to a port forwarded here
            guard let port = Int(text) else { send(0x43, id); return }
            connect(id, to: port)
        case 0x44: // D
            if let connection = connections[id] {
                connection.send(content: payload, completion: .idempotent)
            } else {
                waiting[id, default: []].append(payload)
            }
        case 0x43: // C
            waiting[id] = nil
            connections.removeValue(forKey: id)?.cancel()
        default:
            break
        }
    }

    // MARK: The browser

    /// The page and DevTools ports in Chrome's arguments as Flutter gives them.
    static func ports(in arguments: [String]) -> (debug: Int?, pages: [Int]) {
        let debug = arguments.lazy.compactMap { $0.hasPrefix("--remote-debugging-port=") ? Int($0.dropFirst("--remote-debugging-port=".count)) : nil }.first
        let pages = arguments.filter { !$0.hasPrefix("-") }.compactMap { URLComponents(string: $0) }
            .filter { ["localhost", "127.0.0.1"].contains($0.host ?? "") }.compactMap(\.port)
        return (debug, pages)
    }

    /// Chrome's arguments for this Mac: its own profile in place of the host's folder.
    static func macArguments(_ arguments: [String], profile: String) -> [String] {
        arguments.filter { !$0.hasPrefix("--user-data-dir=") } + ["--user-data-dir=\(profile)"]
    }

    /// Chrome or another Chromium browser on this Mac: `CHROME_EXECUTABLE` first, as Flutter looks.
    static func macChrome() -> String? {
        let home = NSHomeDirectory()
        let candidates = [ProcessInfo.processInfo.environment["CHROME_EXECUTABLE"]].compactMap { $0 } + [
            "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome", "\(home)/Applications/Google Chrome.app/Contents/MacOS/Google Chrome",
            "/Applications/Chromium.app/Contents/MacOS/Chromium", "/Applications/Microsoft Edge.app/Contents/MacOS/Microsoft Edge",
            "/Applications/Brave Browser.app/Contents/MacOS/Brave Browser",
        ]
        return candidates.first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    private func answer(_ id: UInt32, _ object: [String: String]) {
        send(0x52, id, (try? JSONSerialization.data(withJSONObject: object)) ?? Data("{}".utf8))
    }

    private func launch(_ id: UInt32, request: Data) {
        guard let object = (try? JSONSerialization.jsonObject(with: request)) as? [String: Any],
              let arguments = object["arguments"] as? [String] else { answer(id, ["error": "A launch the bridge can’t read."]); return }
        let (debug, pages) = Self.ports(in: arguments)
        for page in Set(pages) {
            do { try forward(page) } catch {
                answer(id, ["error": String(localized: "Port \(page) is taken on this Mac, so the app can’t be shown here: \(error.localizedDescription)")])
                return
            }
        }
        switch mode {
        case .inside:
            answer(id, ["ok": "1"])
            // The app's page in this Mac's browser, to look at; the browser there is the one debugged.
            // `AI_STUDIO_BRIDGE_PAGES=none` leaves it closed, for checks that mustn't open tabs.
            let pages = arguments.filter { !$0.hasPrefix("-") && URL(string: $0)?.scheme?.hasPrefix("http") == true }
            guard ProcessInfo.processInfo.environment["AI_STUDIO_BRIDGE_PAGES"] != "none" else { break }
            for url in pages {
                let open = Process()
                open.executableURL = URL(filePath: "/usr/bin/open")
                open.arguments = ["-g", url]
                try? open.run()
            }
        case .macChrome:
            guard let debug else { answer(id, ["error": "Flutter gave Chrome no DevTools port."]); return }
            guard let chrome = Self.macChrome() else {
                answer(id, ["error": String(localized: "There is no Chrome on this Mac: install Google Chrome, or set CHROME_EXECUTABLE to another Chromium browser.")])
                return
            }
            send(0x50, 0, Data("\(debug)".utf8))
            let profile = FileManager.default.temporaryDirectory.appending(path: "ai-studio-chrome-\(UUID().uuidString.prefix(8))")
            self.profile = profile
            let browser = Process()
            browser.executableURL = URL(filePath: chrome)
            browser.arguments = Self.macArguments(arguments, profile: profile.path(percentEncoded: false))
            let errors = Pipe()
            browser.standardError = errors
            browser.standardOutput = FileHandle.nullDevice
            said = ""
            answered = false
            errors.fileHandleForReading.readabilityHandler = { [weak self] handle in
                let data = handle.availableData
                if data.isEmpty { handle.readabilityHandler = nil }
                guard let self else { return }
                self.queue.async {
                    guard !self.answered else { return }
                    self.said += String(decoding: data, as: UTF8.self)
                    if let match = self.said.firstMatch(of: /DevTools listening on (ws:\/\/\S+)/) {
                        self.answered = true
                        self.answer(id, ["ws": String(match.1)])
                    } else if data.isEmpty {
                        self.answered = true
                        self.answer(id, ["error": String(localized: "Chrome on this Mac stopped: \(self.said.suffix(2000))")])
                    }
                }
            }
            do {
                try browser.run()
                self.browser = browser
            } catch {
                answer(id, ["error": error.localizedDescription])
            }
        }
    }

    private func closeBrowser() {
        if let browser, browser.isRunning {
            browser.terminate()
            // Chrome writes its profile as it quits; the profile goes after.
            let deadline = Date.now.addingTimeInterval(5)
            while browser.isRunning, Date.now < deadline { usleep(50_000) }
        }
        browser = nil
        for listener in listeners { listener.cancel() }
        listeners = []
        if let profile { try? FileManager.default.removeItem(at: profile) }
        profile = nil
    }

    // MARK: Connections

    /// This Mac's `127.0.0.1:<port>` reaches the same port on the host.
    private func forward(_ port: Int) throws {
        guard let number = NWEndpoint.Port(rawValue: UInt16(clamping: port)) else { return }
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: number)
        let listener = try NWListener(using: parameters)
        listener.newConnectionHandler = { [weak self] connection in
            guard let self else { connection.cancel(); return }
            self.queue.async {
                let id = self.nextID
                self.nextID &+= 1
                self.send(0x4F, id, Data("\(port)".utf8))
                self.adopt(connection, id: id)
            }
        }
        listener.start(queue: queue)
        listeners.append(listener)
    }

    /// The host's connection reaches `127.0.0.1:<port>` on this Mac — Chrome's DevTools.
    private func connect(_ id: UInt32, to port: Int) {
        guard let number = NWEndpoint.Port(rawValue: UInt16(clamping: port)) else { send(0x43, id); return }
        adopt(NWConnection(host: "127.0.0.1", port: number, using: .tcp), id: id)
    }

    private func adopt(_ connection: NWConnection, id: UInt32) {
        connections[id] = connection
        for data in waiting.removeValue(forKey: id) ?? [] { connection.send(content: data, completion: .idempotent) }
        connection.stateUpdateHandler = { [weak self] state in
            switch state {
            case .failed, .cancelled:
                guard let self else { return }
                if self.connections.removeValue(forKey: id) != nil { self.send(0x43, id) }
            default:
                break
            }
        }
        receive(connection, id: id)
        connection.start(queue: queue)
    }

    private func receive(_ connection: NWConnection, id: UInt32) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, complete, error in
            guard let self else { return }
            if let data, !data.isEmpty { self.send(0x44, id, data) }
            if complete || error != nil {
                if self.connections.removeValue(forKey: id) != nil { self.send(0x43, id) }
                connection.cancel()
                return
            }
            self.receive(connection, id: id)
        }
    }

    private static func quote(_ word: String) -> String {
        "'" + word.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}
