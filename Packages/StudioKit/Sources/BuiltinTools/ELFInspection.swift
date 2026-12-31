import Foundation

/// Translate named ELF64 functions using Xcode's disassembler without loading the binary.
public enum ELFInspection {
    public static func pseudocode(in url: URL) async throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        guard let header = try handle.read(upToCount: 20), header.count == 20,
              header.starts(with: [0x7f, 69, 76, 70, 2, 1, 1]), header[19] == 0,
              header[18] == 183 || header[18] == 62 else { throw CocoaError(.fileReadUnsupportedScheme) }
        let arm = header[18] == 183
        let result = try await ProcessRunner.run("/usr/bin/xcrun", ["llvm-objdump", "-d", "--no-show-raw-insn", url.path],
                                                 timeout: .seconds(15), limit: 2_000_000, retainData: true)
        guard result.status == 0, !result.timedOut, result.completeData != nil else { throw CocoaError(.fileReadUnknown) }
        var output = [String]()
        var address: UInt64?
        var name = ""
        var lines = [String]()
        func finish() {
            guard let address, !lines.isEmpty else { return }
            let listing = lines.joined(separator: "\n")
            let code = arm ? AppMachO.Symbol.translate(listing, name: name, address: address)
                           : AppMachO.Symbol.intel(listing, name: name, address: address)
            if let code { output.append("\(name) @ 0x\(String(address, radix: 16))\n\(code)") }
        }
        for line in result.output.split(separator: "\n") {
            let parts = line.split(maxSplits: 1, whereSeparator: \.isWhitespace)
            guard parts.count == 2 else { continue }
            if parts[1].hasPrefix("<"), parts[1].hasSuffix(">:"), let pc = UInt64(parts[0], radix: 16) {
                finish()
                address = pc
                name = String(parts[1].dropFirst().dropLast(2))
                lines = [name + ":"]
            } else if lines.count <= 65, parts[0].last == ":", UInt64(parts[0].dropLast(), radix: 16) != nil {
                let instruction = parts[1].components(separatedBy: " <")[0]
                lines.append("\(parts[0].dropLast()) \(instruction)")
            }
        }
        finish()
        guard !output.isEmpty else { throw CocoaError(.fileReadUnknown) }
        return output.joined(separator: "\n\n")
    }
}
