import Foundation

/// Only a check that returned visible text can establish a recovery point.
public struct CheckedProfile: Codable, Equatable, Sendable {
    public let settings: EngineSettings
    public let idleMinutes: Int
    public let sampling: Sampling
    public let build: String
    public let callsTools: Bool
    public var files: ProfileFiles?

    public init(settings: EngineSettings, idleMinutes: Int, sampling: Sampling, build: String, callsTools: Bool) {
        self.settings = settings
        self.idleMinutes = idleMinutes
        self.sampling = sampling
        self.build = build
        self.callsTools = callsTools
    }

    public func matches(_ other: Self) -> Bool {
        settings == other.settings && sampling == other.sampling && idleMinutes == other.idleMinutes && build == other.build
    }

    public func accepts(_ result: ModelCheck) -> Bool {
        !result.sample.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && (!callsTools || result.callsTools)
    }

    public func recording(in data: Data) throws -> Data {
        let older = Self.history(data).filter { !matches($0) || files != $0.files }
        return try JSONEncoder().encode([self] + older.prefix(2))
    }

    public static func history(_ data: Data) -> [Self] {
        (try? JSONDecoder().decode([Self].self, from: data)) ?? []
    }

    public func apply(modelKey: String, in defaults: UserDefaults = .standard) {
        Sampling.store(sampling, model: settings.model, in: defaults)
        defaults.set(settings.adapter, forKey: EngineSettings.adapterKey(settings.model))
        defaults.set(settings.contextLength ?? 0, forKey: "llamaCpp.contextLength")
        defaults.set(idleMinutes, forKey: "llamaCpp.idleMinutes")
        defaults.set(settings.model, forKey: modelKey)
    }
}
