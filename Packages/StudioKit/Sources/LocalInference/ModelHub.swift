import Foundation

/// A model on Hugging Face, as its search lists it.
public struct HubModel: Sendable, Hashable, Identifiable {
    /// `owner/name`, such as `Qwen/Qwen3-4B`.
    public let id: String
    public let downloads: Int
    public let likes: Int
    /// Its files are shared only with those its owner let in.
    public let isGated: Bool
    public let tags: [String]
    /// How many parameters its safetensors hold, when Hugging Face says.
    public let parameters: Int64?

    public init(id: String, downloads: Int = 0, likes: Int = 0, isGated: Bool = false, tags: [String] = [], parameters: Int64? = nil) {
        self.id = id
        self.downloads = downloads
        self.likes = likes
        self.isGated = isGated
        self.tags = tags
        self.parameters = parameters
    }

    /// Its size as people say it: `0.6B`, `4B`, `685B`.
    public var size: String? {
        guard let parameters, parameters > 0 else { return nil }
        let billions = Double(parameters) / 1_000_000_000
        if billions >= 10 { return "\(Int(billions.rounded()))B" }
        if billions >= 1 { return billions.formatted(.number.precision(.fractionLength(0...1)).locale(Locale(identifier: "en_US_POSIX"))) + "B" }
        return "\(Int((Double(parameters) / 1_000_000).rounded()))M"
    }

    public var owner: String { id.split(separator: "/").first.map(String.init) ?? "" }
    public var name: String { id.split(separator: "/").last.map(String.init) ?? id }
    /// Weights quantized elsewhere — for MLX, AWQ, GPTQ, FP8 and the like — which the engine on a Mac doesn't load;
    /// it quantizes the model's own weights as it loads them instead.
    public var isPrequantized: Bool {
        !Set(tags.map { $0.lowercased() }).isDisjoint(with: ["mlx", "awq", "gptq", "fp8", "4-bit", "8-bit", "bitsandbytes", "compressed-tensors", "exl2", "gguf"])
    }

    /// Its licence, from its tags, such as `apache-2.0`.
    public var license: String? { tags.first { $0.hasPrefix("license:") }.map { String($0.dropFirst("license:".count)) } }
}

/// A file of a model's repository.
public struct HubFile: Sendable, Hashable {
    public let path: String
    public let size: Int64
    /// The SHA-256 of a large file, from Hugging Face's large-file storage; nil for small ones.
    public let sha256: String?

    public init(path: String, size: Int64, sha256: String? = nil) {
        self.path = path
        self.size = size
        self.sha256 = sha256
    }
}

/// One page of a search, and where the next one is.
public struct HubPage: Sendable {
    public let models: [HubModel]
    /// The next page, from Hugging Face's `Link` header; nil on the last.
    public let next: URL?
}

/// How a search is ordered.
public enum HubSort: String, Sendable, CaseIterable {
    case downloads, trendingScore, likes, lastModified
}

/// What a model's card says beyond the search: when it changed, what it was made from, which languages it speaks.
public struct HubCard: Sendable, Hashable {
    public var created: Date?
    public var modified: Date?
    /// The models it was made from, such as `Qwen/Qwen3-4B-Base`.
    public var baseModels: [String] = []
    /// How: `finetune`, `quantized`, `merge`, `adapter`.
    public var relation: String?
    public var languages: [String] = []

    static func parse(_ data: Data) -> HubCard? {
        guard let item = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        let card = item["cardData"] as? [String: Any] ?? [:]
        func strings(_ value: Any?) -> [String] { (value as? [String]) ?? (value as? String).map { [$0] } ?? [] }
        let dates = ISO8601DateFormatter()
        dates.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return HubCard(created: (item["createdAt"] as? String).flatMap(dates.date), modified: (item["lastModified"] as? String).flatMap(dates.date),
                       baseModels: strings(card["base_model"]), relation: card["base_model_relation"] as? String,
                       languages: strings(card["language"]))
    }
}

public struct HubError: LocalizedError, Sendable {
    public let message: String
    public init(_ message: String) { self.message = message }
    public var errorDescription: String? { message }
}

/// Hugging Face's public API: models that generate text with weights in safetensors, which the engine loads,
/// and the files of one.
public enum ModelHub {
    public static let site = URL(string: "https://huggingface.co")!

    /// Models matching `query`, most downloaded first; with an empty query, the most downloaded of all.
    public static func search(_ query: String, limit: Int = 40) async throws -> [HubModel] {
        try await search(query, sort: .downloads, limit: limit).models
    }

    /// The first page of models matching `query`, in `sort`'s order; `next(_:)` reads the ones after it.
    public static func search(_ query: String, sort: HubSort, limit: Int = 100) async throws -> HubPage {
        try await page(searchURL(query, sort: sort, limit: limit))
    }

    /// The page after one.
    public static func next(_ url: URL) async throws -> HubPage {
        try await page(url)
    }

    /// A model's card: dates, base model, languages. Nil when Hugging Face doesn't say.
    public static func card(of id: String) async throws -> HubCard? {
        var components = URLComponents(url: site.appending(path: "api/models/\(id)"), resolvingAgainstBaseURL: false)!
        components.queryItems = ["cardData", "lastModified", "createdAt"].map { URLQueryItem(name: "expand[]", value: $0) }
        return HubCard.parse(try await get(components.url!).data)
    }

    private static func page(_ url: URL) async throws -> HubPage {
        let (data, response) = try await get(url)
        let link = (response as? HTTPURLResponse)?.value(forHTTPHeaderField: "Link")
        return HubPage(models: try parseSearch(data).filter { !$0.isPrequantized }, next: link.flatMap(nextLink))
    }

    /// The `rel="next"` URL of a `Link` header, when it is Hugging Face's.
    static func nextLink(_ header: String) -> URL? {
        for part in header.split(separator: ",") where part.contains("rel=\"next\"") {
            guard let start = part.firstIndex(of: "<"), let end = part.firstIndex(of: ">"), start < end,
                  let url = URL(string: String(part[part.index(after: start)..<end])), url.host() == site.host() else { continue }
            return url
        }
        return nil
    }

    static func searchURL(_ query: String, sort: HubSort, limit: Int) -> URL {
        var components = URLComponents(url: site.appending(path: "api/models"), resolvingAgainstBaseURL: false)!
        // The task, not a tag: embedding and reranking models carry the `text-generation` tag too, though they
        // don't write text (Qwen3-Embedding showed up in the list, 2026-12-15).
        var items = [URLQueryItem(name: "pipeline_tag", value: "text-generation"), URLQueryItem(name: "filter", value: "safetensors"),
                     URLQueryItem(name: "sort", value: sort.rawValue), URLQueryItem(name: "limit", value: String(limit))]
        // Asking for one field asks for all wanted: the parameters come only this way.
        items += ["downloads", "likes", "gated", "tags", "safetensors"].map { URLQueryItem(name: "expand[]", value: $0) }
        let trimmed = query.trimmingCharacters(in: .whitespaces)
        if !trimmed.isEmpty { items.append(URLQueryItem(name: "search", value: trimmed)) }
        components.queryItems = items
        return components.url!
    }

    /// The files at the top of a model's repository.
    public static func files(of id: String) async throws -> [HubFile] {
        try parseTree(try await get(site.appending(path: "api/models/\(id)/tree/main")).data)
    }

    /// What a model is, from its `config.json`: nil when it has none that reads.
    public static func spec(of id: String) async throws -> ModelSpec? {
        ModelSpec.parse(config: try await get(url(of: "config.json", in: id)).data)
    }

    /// Where a file of a model downloads from.
    public static func url(of path: String, in id: String) -> URL {
        site.appending(path: "\(id)/resolve/main/\(path)")
    }

    /// What the engine needs of a model's files: its configuration, tokenizer and safetensors weights; not its
    /// readme, licence or other formats. Empty when it has no safetensors.
    public static func needed(_ files: [HubFile]) -> [HubFile] {
        guard files.contains(where: { $0.path.hasSuffix(".safetensors") }) else { return [] }
        let kept: Set<String> = ["json", "safetensors", "txt", "model", "jinja", "tiktoken"]
        return files.filter { file in
            let name = file.path.lowercased()
            return !name.contains("/") && kept.contains((name as NSString).pathExtension) && !name.hasPrefix("readme")
        }
    }

    /// Bytes the weights take on disk.
    public static func weightsSize(_ files: [HubFile]) -> Int64 {
        files.filter { $0.path.hasSuffix(".safetensors") }.reduce(0) { $0 + $1.size }
    }

    static func parseSearch(_ data: Data) throws -> [HubModel] {
        guard let list = try JSONSerialization.jsonObject(with: data) as? [[String: Any]] else { throw HubError("Hugging Face answered with something else than a list of models.") }
        return list.compactMap { item in
            guard let id = item["id"] as? String else { return nil }
            // `gated` is false, or how access is given: "auto" or "manual".
            let gated = (item["gated"] as? String).map { !$0.isEmpty } ?? (item["gated"] as? Bool ?? false)
            return HubModel(id: id, downloads: item["downloads"] as? Int ?? 0, likes: item["likes"] as? Int ?? 0, isGated: gated,
                            tags: item["tags"] as? [String] ?? [],
                            parameters: ((item["safetensors"] as? [String: Any])?["total"] as? NSNumber)?.int64Value)
        }
    }

    static func parseTree(_ data: Data) throws -> [HubFile] {
        guard let list = try JSONSerialization.jsonObject(with: data) as? [[String: Any]] else { throw HubError("Hugging Face answered with something else than a list of files.") }
        return list.compactMap { item in
            guard item["type"] as? String == "file", let path = item["path"] as? String else { return nil }
            let lfs = item["lfs"] as? [String: Any]
            let size = (item["size"] as? NSNumber)?.int64Value ?? 0
            return HubFile(path: path, size: size, sha256: lfs?["oid"] as? String)
        }
    }

    private static func get(_ url: URL) async throws -> (data: Data, response: URLResponse) {
        var request = URLRequest(url: url)
        request.timeoutInterval = 30
        let (data, response) = try await URLSession.shared.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard status == 200 else {
            if status == 401 || status == 403 { throw HubError("Hugging Face shares this model only with those its owner let in.") }
            if status == 404 { throw HubError("Hugging Face has no such model.") }
            throw HubError("Hugging Face answered \(status).")
        }
        return (data, response)
    }
}
