import Foundation

/// GPU code objects: AMDGPU (EM_AMDGPU) and NVIDIA cubin (EM_CUDA) ELF files.
/// Targets come from the ELF header, kernels from symbol and section names. Code, metadata maps and
/// kernel descriptors are not decoded, and nothing is loaded on a device.
enum GPUCodeObject {
    static let amdMachines: [UInt64: String] = [
        0x20: "gfx600", 0x21: "gfx601", 0x22: "gfx700", 0x23: "gfx701", 0x24: "gfx702", 0x25: "gfx703", 0x26: "gfx704",
        0x28: "gfx801", 0x29: "gfx802", 0x2a: "gfx803", 0x2b: "gfx810", 0x2c: "gfx900", 0x2d: "gfx902", 0x2e: "gfx904",
        0x2f: "gfx906", 0x30: "gfx908", 0x31: "gfx909", 0x32: "gfx90c", 0x33: "gfx1010", 0x34: "gfx1011", 0x35: "gfx1012",
        0x36: "gfx1030", 0x37: "gfx1031", 0x38: "gfx1032", 0x39: "gfx1033", 0x3a: "gfx602", 0x3b: "gfx705", 0x3c: "gfx805",
        0x3d: "gfx1035", 0x3e: "gfx1034", 0x3f: "gfx90a", 0x40: "gfx940", 0x41: "gfx1100", 0x42: "gfx1013", 0x43: "gfx1150",
        0x44: "gfx1103", 0x45: "gfx1036", 0x46: "gfx1101", 0x47: "gfx1102", 0x48: "gfx1200", 0x4a: "gfx1151", 0x4b: "gfx941",
        0x4c: "gfx942", 0x4e: "gfx1201", 0x4f: "gfx950", 0x51: "gfx9-generic", 0x52: "gfx10-1-generic",
        0x53: "gfx10-3-generic", 0x54: "gfx11-generic", 0x55: "gfx1152", 0x58: "gfx1153", 0x59: "gfx12-generic",
        0x5f: "gfx9-4-generic",
    ]

    /// Rows for the `gpuCodeObject` group, or nil when the machine is not a GPU.
    static func rows(machine: UInt64, flags: UInt64, osABI: UInt8, abiVersion: UInt8,
                     sectionNames: [String], definedNames: Set<String>, notes: [(owner: String, kind: UInt64, size: Int)]) -> [String]? {
        switch machine {
        case 224: return amd(flags: flags, osABI: osABI, abiVersion: abiVersion, definedNames: definedNames, notes: notes)
        case 190: return nvidia(flags: flags, osABI: osABI, abiVersion: abiVersion, sectionNames: sectionNames)
        default: return nil
        }
    }

    static func amd(flags: UInt64, osABI: UInt8, abiVersion: UInt8, definedNames: Set<String>,
                    notes: [(owner: String, kind: UInt64, size: Int)]) -> [String] {
        let mach = flags & 0xff
        let runtimes: [UInt8: String] = [64: "HSA", 65: "PAL", 66: "Mesa3D"]
        var rows = ["vendor = AMD", "target = \(amdMachines[mach] ?? "unknown(0x\(String(mach, radix: 16)))")",
                    "runtime = \(runtimes[osABI] ?? "osABI(\(osABI))")"]
        if osABI == 64 {
            // ELFABIVERSION_AMDGPU_HSA_V2…V6 are 0…4; code object v2 predates the header flags below.
            rows.append("codeObjectVersion = \(Int(abiVersion) + 2)")
            if abiVersion >= 2 {
                let modes = ["unsupported", "any", "off", "on"]
                rows.append("xnack = \(modes[Int(flags >> 8 & 3)])")
                rows.append("sramecc = \(modes[Int(flags >> 10 & 3)])")
            } else if abiVersion == 1 {
                rows.append("xnack = \(flags & 0x100 != 0 ? "on" : "off")")
                rows.append("sramecc = \(flags & 0x200 != 0 ? "on" : "off")")
            }
            if abiVersion >= 4 { rows.append("genericVersion = \(flags >> 24 & 0xff)") }
        }
        for note in notes where note.owner == "AMDGPU" || note.owner == "AMD" {
            rows.append(note.kind == 32 ? "metadata = msgpack bytes=\(note.size) notDecoded"
                                        : "note \(note.owner) type=\(note.kind) bytes=\(note.size)")
        }
        let kernels = definedNames.filter { $0.hasSuffix(".kd") }.map { String($0.dropLast(3)) }.sorted()
        rows.append("kernelCount = \(kernels.count)")
        rows += kernels.prefix(2000).map { "kernel \($0.debugDescription)" }
        return rows
    }

    static func nvidia(flags: UInt64, osABI: UInt8, abiVersion: UInt8, sectionNames: [String]) -> [String] {
        // ELFOSABI_CUDA (51) keeps the SM in the low byte; the newer ABI (0x41) moves it to bits 8–15.
        let sm = osABI == 0x41 ? flags >> 8 & 0xff : flags & 0xff
        var rows = ["vendor = NVIDIA", "target = sm_\(sm)", "runtime = CUDA osABI=\(osABI) abiVersion=\(abiVersion)"]
        if osABI != 0x41 {
            let virtualSM = flags >> 16 & 0xff
            if virtualSM != 0 { rows.append("virtualTarget = compute_\(virtualSM)") }
            rows.append("addressSize = \(flags & 0x400 != 0 ? 64 : 32)")
        }
        let kernels = sectionNames.compactMap { name -> String? in
            name.hasPrefix(".nv.info.") ? String(name.dropFirst(".nv.info.".count)) : nil
        }.sorted()
        rows.append("kernelCount = \(kernels.count)")
        rows.append("constantBanks = \(sectionNames.filter { $0.hasPrefix(".nv.constant") }.count)")
        rows.append("sharedSections = \(sectionNames.filter { $0.hasPrefix(".nv.shared.") }.count)")
        rows += kernels.prefix(2000).map { "kernel \($0.debugDescription)" }
        return rows
    }
}
