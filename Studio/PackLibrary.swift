import AgentKit
import AppKit
import Environments
import Foundation
import Observation
import Store

/// The packs on this Mac, in `~/.ai-studio/packs`, and AI Studio's own: what Library → Packs lists and projects link
/// to. A pack cloned from git is brought up to date by Update, which pulls it; a change to one reaches every
/// project that links it, at its next task's turn.
@MainActor @Observable
final class PackLibrary {
    static let shared = PackLibrary()

    /// The packs in the folder, by name.
    private(set) var installed: [Pack] = []
    /// What a git command of a pack is doing or said, by the pack's id; "" for a new one being cloned.
    private(set) var working: [String: String] = [:]
    var problem: String?
    /// What git said when a pack's update in the background failed, by its id, until one goes.
    private(set) var failed: [String: String] = [:]

    /// When packs cloned from git are pulled by themselves; a pack's Update pulls it any time.
    enum AutoUpdate: String, CaseIterable, Identifiable {
        case off, launch, daily
        var id: String { rawValue }
        var title: String {
            switch self {
            case .off: String(localized: "Only with Update")
            case .launch: String(localized: "When AI Studio opens")
            case .daily: String(localized: "Once a day")
            }
        }
    }

    static let autoUpdateKey = "Packs.autoUpdate"
    static let lastAutoUpdateKey = "Packs.lastAutoUpdate"

    var autoUpdate: AutoUpdate {
        didSet {
            UserDefaults.standard.set(autoUpdate.rawValue, forKey: Self.autoUpdateKey)
            // Chosen now, it is due now.
            if autoUpdate != .off, autoUpdate != oldValue { Task { await updateAll() } }
        }
    }

    private var autoUpdates: Task<Void, Never>?

    private init() {
        autoUpdate = UserDefaults.standard.string(forKey: Self.autoUpdateKey).flatMap(AutoUpdate.init) ?? .off
        reload()
    }

    /// Pulls the packs as chosen: at launch, or at launch when a day has passed since the last time and then each
    /// hour a day has. Called once, as AI Studio opens.
    func startAutoUpdates() {
        #if DEBUG
        if UserDefaults.standard.bool(forKey: "StudioDemo") { return }
        #endif
        guard autoUpdates == nil else { return }
        autoUpdates = Task { [weak self] in
            var launching = true
            while !Task.isCancelled {
                guard let self else { return }
                let last = UserDefaults.standard.object(forKey: Self.lastAutoUpdateKey) as? Date ?? .distantPast
                switch autoUpdate {
                case .off: break
                case .launch: if launching { await updateAll() }
                case .daily: if Date.now.timeIntervalSince(last) >= 24 * 3600 { await updateAll() }
                }
                launching = false
                try? await Task.sleep(for: .seconds(3600))
            }
        }
    }

    /// Pulls every pack cloned from git, one after another; a failure stays by its pack, not in an alert nobody asked for.
    func updateAll() async {
        UserDefaults.standard.set(Date.now, forKey: Self.lastAutoUpdateKey)
        for pack in installed where pack.remote != nil && working[pack.id] == nil {
            failed[pack.id] = await pull(pack)
        }
    }

    func reload() { installed = Packs.installed(in: Self.folder) }

    /// ~/.ai-studio/packs; in a debug build `-StudioPacksFolder <path>` gives the demo its own.
    static var folder: URL {
        #if DEBUG
        if let path = UserDefaults.standard.string(forKey: "StudioPacksFolder") { return URL(filePath: path, directoryHint: .isDirectory) }
        #endif
        return Packs.folder
    }

    /// AI Studio's own, with the built-in skills that are on.
    var base: Pack { Packs.base() }

    /// The packs a project links, in its order, AI Studio's own first; a name no longer installed is passed over.
    /// Read from disk each time: a pack edited or pulled outside AI Studio reaches the next turn, as Library says.
    func linked(_ ids: [String]) -> [Pack] {
        [base] + ids.compactMap { id in Packs.read(Self.folder.appending(path: id, directoryHint: .isDirectory)) }
    }

    /// The project's rules with its packs' under them.
    func rules(of project: Project) -> ProjectRules {
        Packs.rules(project.rules, packs: linked(project.packs))
    }

    /// A pack's skills for one role of a project, the project's packs before AI Studio's own.
    func skills(for handle: String, of project: Project) -> (team: [Skill], base: [Skill]) {
        let roles = Set(AgentProfile.builtIn.map(\.id))
        let packs = linked(project.packs)
        return (Packs.skills(for: handle, packs: packs.filter { $0.layer != .base }, builtInRoles: roles),
                Packs.skills(for: handle, packs: packs.filter { $0.layer == .base }, builtInRoles: roles))
    }

    // MARK: Changing them

    /// A new pack: its folder with pack.md, which says what goes where, and empty roles and skills — no rules.md, whose
    /// text agents would read as rules.
    func create(named name: String) -> Pack? {
        let id = Self.folderName(name)
        let folder = Self.folder.appending(path: id, directoryHint: .isDirectory)
        guard !FileManager.default.fileExists(atPath: folder.path(percentEncoded: false)) else {
            problem = String(localized: "There is a pack named \(id) already.")
            return nil
        }
        do {
            try FileManager.default.createDirectory(at: folder.appending(path: "roles"), withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: folder.appending(path: "skills"), withIntermediateDirectories: true)
            try Self.packFile(name).write(to: folder.appending(path: "pack.md"), atomically: true, encoding: .utf8)
        } catch {
            problem = error.localizedDescription
            return nil
        }
        reload()
        return installed.first { $0.id == id }
    }

    /// Clones a pack from a git repository into the folder.
    func install(from address: String) async {
        let address = address.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !address.isEmpty else { return }
        let name = Self.folderName(((address as NSString).lastPathComponent as NSString).deletingPathExtension)
        let folder = Self.folder.appending(path: name, directoryHint: .isDirectory)
        guard !FileManager.default.fileExists(atPath: folder.path(percentEncoded: false)) else {
            problem = String(localized: "There is a pack named \(name) already.")
            return
        }
        working[""] = String(localized: "Cloning \(address)…")
        defer { working[""] = nil }
        try? FileManager.default.createDirectory(at: Self.folder, withIntermediateDirectories: true)
        if let failure = await Self.git(["clone", "--depth", "1", "--", address, folder.path(percentEncoded: false)], in: Self.folder) {
            problem = failure
            return
        }
        reload()
        if !installed.contains(where: { $0.id == name }) {
            // Not left behind: it would hold the name and show nowhere.
            try? FileManager.default.trashItem(at: folder, resultingItemURL: nil)
            problem = String(localized: "\(address) is not a pack: it has no pack.md, rules.md, roles or skills.")
        }
    }

    /// Pulls a pack cloned from git.
    func update(_ pack: Pack) async {
        if let failure = await pull(pack) { problem = failure }
        failed[pack.id] = nil
    }

    /// Pulls the pack: nil when it went, else what git said.
    private func pull(_ pack: Pack) async -> String? {
        guard let folder = pack.folder, pack.remote != nil else { return nil }
        working[pack.id] = String(localized: "Updating…")
        defer { working[pack.id] = nil }
        let failure = await Self.git(["pull", "--ff-only"], in: folder)
        reload()
        return failure
    }

    /// Moves a pack's folder to the Trash; projects linking it go on without it.
    func remove(_ pack: Pack) {
        guard let folder = pack.folder else { return }
        do { try FileManager.default.trashItem(at: folder, resultingItemURL: nil) } catch { problem = error.localizedDescription }
        reload()
    }

    func reveal(_ pack: Pack?) {
        let folder = pack?.folder ?? Self.folder
        try? FileManager.default.createDirectory(at: Self.folder, withIntermediateDirectories: true)
        NSWorkspace.shared.activateFileViewerSelecting([folder])
    }

    /// Runs git, five minutes at most; nil when it went, else what it said. Nothing waits for a question nobody
    /// would see: no password prompt, no SSH host-key or passphrase question — an address that needs one fails with
    /// git's message.
    private static func git(_ arguments: [String], in folder: URL) async -> String? {
        let command = "GIT_TERMINAL_PROMPT=0 GIT_SSH_COMMAND='ssh -o BatchMode=yes' git " + arguments.map { "'" + $0.replacingOccurrences(of: "'", with: "'\\''") + "'" }.joined(separator: " ")
        do {
            let result = try await LocalHost().run(command, in: folder.path(percentEncoded: false), timeout: .seconds(300))
            guard result.status != 0 else { return nil }
            let said = result.output.trimmingCharacters(in: .whitespacesAndNewlines)
            return said.isEmpty ? "git \(arguments.first ?? "") failed (\(result.status))." : said
        } catch {
            return error.localizedDescription
        }
    }

    /// A name as a folder: letters, digits and dashes.
    static func folderName(_ name: String) -> String {
        let cleaned = name.lowercased().map { $0.isLetter || $0.isNumber ? $0 : "-" }
        let joined = String(cleaned).split(separator: "-").joined(separator: "-")
        return joined.isEmpty ? "pack" : joined
    }

    static func packFile(_ name: String) -> String {
        """
        ---
        name: \(name)
        description: What this pack is for, in a line.
        ---
        Rules and skills for every project that links this pack. rules.md holds the rules for every role (branch and
        commit templates, notes, and a part for one role after a `<!-- agent: dev -->` line); roles/<handle>.md, rules
        for one role; skills/<name>/SKILL.md, skills — `roles: dev, review` in a skill's front matter gives it only to
        those roles.

        """
    }
}
