import Foundation
import MCP
import System

/// Standard input as the MCP server reads it, with the client's `initialize` made readable to the Swift SDK: the SDK
/// takes a capability's `experimental` entries as strings only, and Codex sends objects there — its handshake failed
/// with "The data couldn't be read because it isn't in the correct format", and Codex had none of AI Studio's tools
/// (2026-12-14). Those entries, and `extensions`, mean nothing to these servers, so they are dropped; every other
/// message passes as it came.
enum LenientStdio {
    static func transport() -> StdioTransport {
        var ends: [Int32] = [0, 0]
        guard pipe(&ends) == 0 else { return StdioTransport() }
        let writer = FileHandle(fileDescriptor: ends[1], closeOnDealloc: true)
        let thread = Thread {
            var pending = Data()
            while true {
                let chunk = FileHandle.standardInput.availableData
                if chunk.isEmpty { break }
                pending.append(chunk)
                while let newline = pending.firstIndex(of: 0x0A) {
                    let line = pending[pending.startIndex..<newline]
                    pending.removeSubrange(pending.startIndex...newline)
                    writer.write(cleaned(Data(line)) + Data([0x0A]))
                }
            }
            if !pending.isEmpty { writer.write(cleaned(pending)) }
            try? writer.close()
        }
        thread.start()
        return StdioTransport(input: FileDescriptor(rawValue: ends[0]))
    }

    /// The message with an `initialize` request's client capabilities kept to what the SDK reads.
    static func cleaned(_ line: Data) -> Data {
        guard line.range(of: Data("initialize".utf8)) != nil,
              var message = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
              message["method"] as? String == "initialize",
              var params = message["params"] as? [String: Any],
              var capabilities = params["capabilities"] as? [String: Any] else { return line }
        if let experimental = capabilities["experimental"] as? [String: Any] {
            let strings = experimental.filter { $0.value is String }
            capabilities["experimental"] = strings.isEmpty ? nil : strings
        } else {
            capabilities["experimental"] = nil
        }
        capabilities["extensions"] = nil
        params["capabilities"] = capabilities
        message["params"] = params
        return (try? JSONSerialization.data(withJSONObject: message)) ?? line
    }
}
