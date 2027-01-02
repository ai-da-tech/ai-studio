import Foundation

/// Recorded Linux crashes: notes of an ELF core file. Threads come from NT_PRSTATUS with the pending signal and
/// general registers (x86-64 and AArch64), the process from NT_PRPSINFO, the fault from NT_SIGINFO and mapped
/// files from NT_FILE. Memory is not read, and mappings are candidates, not proof of the loaded binaries.
enum ELFCore {
    static let maxRows = 2000
    static let x86Registers = ["r15", "r14", "r13", "r12", "rbp", "rbx", "r11", "r10", "r9", "r8", "rax", "rcx", "rdx",
                               "rsi", "rdi", "orig_rax", "rip", "cs", "eflags", "rsp", "ss", "fs_base", "gs_base",
                               "ds", "es", "fs", "gs"]
    static let arm64Registers = (0...30).map { "x\($0)" } + ["sp", "pc", "pstate"]
    static let signals = [1: "SIGHUP", 2: "SIGINT", 3: "SIGQUIT", 4: "SIGILL", 5: "SIGTRAP", 6: "SIGABRT", 7: "SIGBUS",
                          8: "SIGFPE", 9: "SIGKILL", 10: "SIGUSR1", 11: "SIGSEGV", 12: "SIGUSR2", 13: "SIGPIPE",
                          14: "SIGALRM", 15: "SIGTERM", 24: "SIGXCPU", 25: "SIGXFSZ", 31: "SIGSYS"]

    struct Note { let kind: UInt64; let desc: Data }

    struct Report { var process = [String](); var threads = [String](); var mappings = [String](); var incomplete = false }

    static func signal(_ number: UInt64) -> String { signals[Int(number)].map { "\($0)(\(number))" } ?? String(number) }

    static func decode(_ notes: [Note], wide: Bool, little: Bool, machine: UInt64) -> Report {
        var report = Report()
        func u(_ data: Data, _ at: Int, _ width: Int) -> UInt64 {
            guard at >= 0, at + width <= data.count else { return 0 }
            let bytes = data[(data.startIndex + at)..<(data.startIndex + at + width)]
            return (little ? bytes.reversed() : Array(bytes)).reduce(0) { $0 << 8 | UInt64($1) }
        }
        func text(_ data: Data, _ at: Int, _ count: Int) -> String {
            guard at + count <= data.count else { return "" }
            let bytes = data[(data.startIndex + at)..<(data.startIndex + at + count)].prefix { $0 != 0 }
            return String(decoding: bytes, as: UTF8.self).trimmingCharacters(in: .whitespaces)
        }
        func hex(_ value: UInt64) -> String { "0x" + String(value, radix: 16) }
        let word = wide ? 8 : 4
        var threadIndex = 0
        for note in notes {
            let d = note.desc
            switch note.kind {
            case 1:  // NT_PRSTATUS: elf_siginfo, cursig, sigpend, sighold, pid, ppid, pgrp, sid, four timevals, registers.
                let pidAt = wide ? 32 : 24, regsAt = wide ? 112 : 72
                guard d.count >= pidAt + 16 else { report.incomplete = true; continue }
                var row = "thread \(threadIndex) tid=\(u(d, pidAt, 4)) signal=\(signal(u(d, 12, 2)))"
                let names: [String]? = wide && machine == 62 ? x86Registers : wide && machine == 183 ? arm64Registers : nil
                if let names, d.count >= regsAt + names.count * 8 {
                    row += " " + names.enumerated().map { "\($1)=\(hex(u(d, regsAt + $0 * 8, 8)))" }.joined(separator: " ")
                } else {
                    row += " registers=notDecoded bytes=\(max(0, d.count - regsAt))"
                }
                if threadIndex == 0 { report.process.append("crashingThread = tid \(u(d, pidAt, 4))") }
                threadIndex += 1
                if report.threads.count < maxRows { report.threads.append(row) } else { report.incomplete = true }
            case 3 where wide && d.count >= 136:  // NT_PRPSINFO (64-bit layout).
                report.process += ["pid = \(u(d, 24, 4))", "ppid = \(u(d, 28, 4))", "uid = \(u(d, 16, 4))",
                                   "state = \(String(UnicodeScalar(UInt8(u(d, 1, 1)))))",
                                   "command = \(text(d, 40, 16).debugDescription)", "arguments = \(text(d, 56, 80).debugDescription)"]
            case 0x5349_4749 where d.count >= 24:  // NT_SIGINFO: signo, errno, code, then the fault address.
                let signo = u(d, 0, 4), code = u(d, 8, 4)
                var row = "signal = \(signal(signo)) code=\(Int32(truncatingIfNeeded: code))"
                if [4, 7, 8, 11].contains(signo) { row += " address=\(hex(u(d, wide ? 16 : 12, word)))" }
                report.process.append(row)
            case 0x4649_4c45:  // NT_FILE: count, page size, (start, end, page offset) triples, then NUL-separated names.
                let count = Int(u(d, 0, word)), page = u(d, word, word)
                let namesAt = 2 * word + count * 3 * word
                guard count >= 0, count <= 1_000_000, namesAt <= d.count else { report.incomplete = true; continue }
                // Every name ends with NUL, so the split leaves one empty piece after the last name.
                var paths = d[(d.startIndex + namesAt)...].split(separator: 0, omittingEmptySubsequences: false)
                if paths.last?.isEmpty == true { paths.removeLast() }
                report.process.append("mappedFiles = \(count)")
                for index in 0..<count {
                    guard report.mappings.count < maxRows else { report.incomplete = true; break }
                    let at = 2 * word + index * 3 * word
                    let path = index < paths.count ? String(decoding: paths[index], as: UTF8.self) : "unnamed"
                    report.mappings.append("\(hex(u(d, at, word)))-\(hex(u(d, at + word, word))) offset=\(hex(u(d, at + 2 * word, word) &* page)) \(path.debugDescription)")
                }
                if paths.count < count { report.incomplete = true }
            case 6:  // NT_AUXV: only the entry point and the executable name pointer are worth showing.
                var at = 0
                while at + 2 * word <= d.count {
                    let key = u(d, at, word), value = u(d, at + word, word)
                    if key == 0 { break }
                    if key == 9 { report.process.append("auxvEntry = \(hex(value))") }
                    at += 2 * word
                }
            default:
                break
            }
        }
        report.process.insert("threads = \(threadIndex)", at: 0)
        return report
    }
}
