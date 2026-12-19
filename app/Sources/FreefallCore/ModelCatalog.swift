import Foundation

/// Fetches, filters, and ranks available model IDs per provider so Settings > Models
/// can show a selectable list alongside offline curated fallbacks and Custom… entry.
///
/// Security rules match `KeyCheck` and `src/freefall/config.py`:
/// - API keys only go in HTTP headers (never query strings).
/// - Disallowed custom base URLs (remote cleartext http, credentials in URL) never get sent.
/// - OpenRouter's public catalog (`openrouter.ai`) never receives an API key.
/// - Errors are scrubbed with `KeyCheck.safeErrorDetail` and never echo credentials.
public enum ModelCatalog {
    /// Maximum response size accepted when reading a provider's model catalog (OpenRouter is ~1-2 MB).
    public static let maxResponseBytes = 16 * 1024 * 1024

    public enum Source: Equatable, Sendable {
        case live
        case suggested
    }

    public struct Result: Equatable, Sendable {
        public let models: [String]
        public let source: Source
        public let host: String?
        public let note: String?

        public init(models: [String], source: Source, host: String? = nil, note: String? = nil) {
            self.models = models
            self.source = source
            self.host = host
            self.note = note
        }
    }

    public enum RequestPlan: Equatable, Sendable {
        case send(URLRequest, host: String)
        case missingKey(provider: String)
        case invalidKey(String)
        case disallowedBaseURL
        case unsupported
    }

    public static func supportsLiveList(provider: String) -> Bool {
        switch provider {
        case "OpenRouter", "OpenAI", "Anthropic", "Gemini", "DeepSeek", "Local":
            return true
        default:
            return false
        }
    }

    private static let curatedByProvider: [String: [String]] = [
        "OpenAI": [
            "gpt-6-luna", "gpt-6.3-astra", "gpt-6.1-terra",
            "gpt-5", "gpt-5-mini",
            "gpt-4.1", "gpt-4.1-mini",
            "gpt-4o", "gpt-4o-mini",
        ],
        "Anthropic": [
            "claude-haiku-5-5", "claude-sonnet-4-6", "claude-opus-4-6",
            "claude-sonnet-4-5", "claude-haiku-4-5",
        ],
        "Gemini": [
            "gemini-3.1-flash-lite", "gemini-3.5-flash-lite", "gemini-4-neon",
            "gemini-2.5-flash", "gemini-2.5-pro", "gemini-2.5-flash-lite",
        ],
        "OpenRouter": [
            "anthropic/claude-haiku-5.5", "openai/gpt-6-luna", "google/gemini-3.1-flash-lite",
            "anthropic/claude-sonnet-4.5", "openai/gpt-4.1", "google/gemini-2.5-flash",
            "qwen/qwen2.5-vl-72b-instruct",
        ],
        "DeepSeek": [
            "deepseek-flash", "deepseek-chat", "deepseek-reasoner",
        ],
        "Local": [
            "qwen3-vl:4b-instruct", "qwen2.5vl:7b", "llama3.2-vision:11b", "gemma3:12b",
        ],
        ChatGPTPlan.providerName: ["default"],
        "Demo": ["demo"],
    ]

    /// Curated offline fallback models, deduplicated in order, starting with the provider's preselected model.
    public static func suggested(provider: String, picks: ModelPicks = .shared) -> [String] {
        var candidates: [String] = [
            ModelChoice.preselectedModel(provider: provider, picks: picks),
            BrainLaunch.provider(named: provider).defaultModel,
        ]
        if let extra = curatedByProvider[provider] {
            candidates.append(contentsOf: extra)
        }
        return deduplicate(candidates)
    }

    public static func suggestedResult(provider: String, picks: ModelPicks = .shared,
                                       host: String? = nil, note: String? = nil) -> Result {
        Result(models: suggested(provider: provider, picks: picks), source: .suggested, host: host, note: note)
    }

    // MARK: - Request planning

    public static func plan(provider: String, key: String? = nil, baseURL: String? = nil,
                            allowCleartext: Bool = false) -> RequestPlan {
        let custom = normalizeBaseURL(baseURL)

        switch provider {
        case "Local":
            let effectiveBase = custom.isEmpty ? "http://127.0.0.1:11434/v1" : custom
            guard KeyCheck.brainAllows(baseURL: effectiveBase, allowCleartext: allowCleartext) else {
                return .disallowedBaseURL
            }
            let target = effectiveBase.hasSuffix("/api/tags") ? effectiveBase : effectiveBase + "/models"
            guard let url = URL(string: target), let host = url.host, !host.isEmpty else {
                return .disallowedBaseURL
            }
            let timeout: TimeInterval = Disclosure.isLoopback(host: host) ? 3 : 10
            var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: timeout)
            req.httpMethod = "GET"
            req.setValue("application/json", forHTTPHeaderField: "Accept")
            return .send(req, host: host)

        case "OpenRouter":
            let defaultBase = "https://openrouter.ai/api/v1"
            let isCustom = !custom.isEmpty && custom != defaultBase
            if isCustom && !KeyCheck.brainAllows(baseURL: custom, allowCleartext: allowCleartext) {
                return .disallowedBaseURL
            }
            let effectiveBase = isCustom ? custom : defaultBase
            guard let url = URL(string: effectiveBase + "/models"), let host = url.host, !host.isEmpty else {
                return .disallowedBaseURL
            }
            var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 12)
            req.httpMethod = "GET"
            req.setValue("application/json", forHTTPHeaderField: "Accept")
            if isCustom {
                let trimmed = key?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                if !trimmed.isEmpty {
                    if let issue = KeyCheck.keyIssue(trimmed) { return .invalidKey(issue) }
                    req.setValue("Bearer \(trimmed)", forHTTPHeaderField: "Authorization")
                }
            }
            return .send(req, host: host)

        case "OpenAI", "Anthropic", "Gemini", "DeepSeek":
            guard let route = KeyCheck.route(provider) else { return .unsupported }
            let trimmed = key?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            guard !trimmed.isEmpty else { return .missingKey(provider: provider) }
            if let issue = KeyCheck.keyIssue(trimmed) { return .invalidKey(issue) }

            let isCustom = !custom.isEmpty && custom != route.base
            if isCustom && !KeyCheck.brainAllows(baseURL: custom, allowCleartext: allowCleartext) {
                return .disallowedBaseURL
            }
            let path: String
            switch provider {
            case "Anthropic": path = isCustom ? "/models" : "/models?limit=100"
            case "Gemini": path = isCustom ? "/models" : "/models?pageSize=200"
            default: path = "/models"
            }
            let effectiveBase = isCustom ? custom : route.base
            guard let url = URL(string: effectiveBase + path), let host = url.host, !host.isEmpty else {
                return .disallowedBaseURL
            }
            var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 10)
            req.httpMethod = "GET"
            req.setValue("application/json", forHTTPHeaderField: "Accept")
            for (h, v) in route.headers(trimmed) { req.setValue(v, forHTTPHeaderField: h) }
            return .send(req, host: host)

        default:
            return .unsupported
        }
    }

    // MARK: - Parsing and ranking

    private static let openAIExcluded = [
        "embedding", "whisper", "transcribe", "diarize", "tts",
        "dall-e", "gpt-image", "chatgpt-image", "moderation",
        "realtime", "-audio", "audio-", "babbage", "davinci",
        "curie", "ada", "sora", "instruct", "gpt-3.5",
        "search-preview", "search-api",
    ]

    private static let geminiExcluded = [
        "embedding", "aqa", "imagen", "veo", "tts", "native-audio",
        "live", "lyria", "chirp", "robotics", "tuning", "bisociative",
        "gemini-1.0", "gemini-pro-vision",
    ]

    private static let anthropicExcluded = ["embedding", "tts", "whisper", "moderation"]
    private static let deepSeekExcluded = ["embedding", "tts", "whisper", "asr", "moderation"]

    private static let genericExcluded = [
        "embedding", "whisper", "transcribe", "tts", "dall-e",
        "moderation", "realtime", "imagen", "veo", "aqa",
    ]

    /// Parses a provider's `/models` (or Ollama `/api/tags`) JSON response into a filtered, prioritized list of IDs.
    public static func parse(provider: String, data: Data, picks: ModelPicks = .shared) -> [String] {
        guard !data.isEmpty,
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return []
        }
        let suggestedList = suggested(provider: provider, picks: picks)

        switch provider {
        case "OpenAI":
            return parseOpenAI(root: root, suggested: suggestedList)
        case "Gemini":
            return parseGemini(root: root, suggested: suggestedList)
        case "Anthropic":
            return parseSimpleData(root: root, excluded: anthropicExcluded, suggested: suggestedList)
        case "OpenRouter":
            return parseOpenRouter(root: root, suggested: suggestedList)
        case "DeepSeek":
            return parseSimpleData(root: root, excluded: deepSeekExcluded, suggested: suggestedList)
        case "Local":
            return parseLocal(root: root, suggested: suggestedList)
        default:
            return []
        }
    }

    private static func parseOpenAI(root: [String: Any], suggested: [String]) -> [String] {
        guard let rows = root["data"] as? [[String: Any]] else { return [] }
        let entries: [(id: String, created: Double)] = rows.compactMap { row in
            guard let id = trimmedString(row["id"]) else { return nil }
            let created: Double
            if let num = row["created"] as? NSNumber, CFGetTypeID(num) != CFBooleanGetTypeID() {
                created = num.doubleValue
            } else {
                created = -.infinity
            }
            return (id, created)
        }
        guard !entries.isEmpty else { return [] }
        let filtered = entries.filter { !containsAny($0.id, terms: openAIExcluded) }
        let active = filtered.isEmpty ? entries : filtered
        let sorted = active.sorted { lhs, rhs in
            let lDated = isDatedSnapshot(lhs.id)
            let rDated = isDatedSnapshot(rhs.id)
            if lDated != rDated { return !lDated }
            if lhs.created != rhs.created { return lhs.created > rhs.created }
            return lhs.id < rhs.id
        }.map(\.id)
        return prioritize(models: sorted, suggested: suggested)
    }

    private static func parseGemini(root: [String: Any], suggested: [String]) -> [String] {
        let rawIds: [String]
        if let rows = root["models"] as? [[String: Any]] {
            rawIds = rows.compactMap { row in
                guard var name = trimmedString(row["name"]) else { return nil }
                if name.hasPrefix("models/") {
                    name = String(name.dropFirst("models/".count))
                }
                guard !name.isEmpty else { return nil }
                if let methods = row["supportedGenerationMethods"] as? [String],
                   !methods.contains("generateContent") {
                    return nil
                }
                return name
            }
        } else if let rows = root["data"] as? [[String: Any]] {
            rawIds = rows.compactMap { trimmedString($0["id"]) }
        } else {
            return []
        }
        guard !rawIds.isEmpty else { return [] }
        let filtered = rawIds.filter { !containsAny($0, terms: geminiExcluded) }
        let active = filtered.isEmpty ? rawIds : filtered
        let sorted = active.sorted { lhs, rhs in
            let lRev = isDatedSnapshot(lhs) || isGeminiNumberedRevision(lhs)
            let rRev = isDatedSnapshot(rhs) || isGeminiNumberedRevision(rhs)
            if lRev != rRev { return !lRev }
            let cmp = lhs.localizedStandardCompare(rhs)
            if cmp != .orderedSame { return cmp == .orderedDescending }
            return lhs < rhs
        }
        return prioritize(models: sorted, suggested: suggested)
    }

    private static func parseSimpleData(root: [String: Any], excluded: [String], suggested: [String]) -> [String] {
        guard let rows = root["data"] as? [[String: Any]] else { return [] }
        let rawIds = rows.compactMap { trimmedString($0["id"]) }
        guard !rawIds.isEmpty else { return [] }
        let filtered = rawIds.filter { !containsAny($0, terms: excluded) }
        let active = filtered.isEmpty ? rawIds : filtered
        return prioritize(models: active, suggested: suggested)
    }

    private static func parseOpenRouter(root: [String: Any], suggested: [String]) -> [String] {
        guard let rows = root["data"] as? [[String: Any]] else { return [] }
        let allIds = rows.compactMap { trimmedString($0["id"]) }
        guard !allIds.isEmpty else { return [] }

        let hasArchitecture = rows.contains { $0["architecture"] is [String: Any] }
        let filtered: [String]
        if hasArchitecture {
            filtered = rows.compactMap { row -> String? in
                guard let id = trimmedString(row["id"]) else { return nil }
                let arch = row["architecture"] as? [String: Any] ?? [:]
                let outputs = (arch["output_modalities"] as? [String]) ?? ["text"]
                guard outputs.contains("text") else { return nil }
                let inputs = (arch["input_modalities"] as? [String]) ?? []
                guard inputs.contains("image") else { return nil }
                if let params = row["supported_parameters"] as? [String], !params.isEmpty,
                   !params.contains("tools") {
                    return nil
                }
                return id
            }
        } else {
            filtered = allIds.filter { !containsAny($0, terms: genericExcluded) }
        }
        let active = filtered.isEmpty ? allIds : filtered
        let sorted = active.sorted()
        return prioritize(models: sorted, suggested: suggested)
    }

    private static func parseLocal(root: [String: Any], suggested: [String]) -> [String] {
        let rawIds: [String]
        if let rows = root["data"] as? [[String: Any]] {
            rawIds = rows.compactMap { trimmedString($0["id"]) }
        } else if let rows = root["models"] as? [[String: Any]] {
            rawIds = rows.compactMap { trimmedString($0["name"]) }
        } else {
            return []
        }
        let unique = deduplicate(rawIds)
        guard !unique.isEmpty else { return [] }

        let localDefault = BrainLaunch.provider(named: "Local").defaultModel
        func isVision(_ id: String) -> Bool {
            if id == localDefault { return true }
            let lower = id.lowercased()
            return ModelChoice.visionHints.contains { lower.contains($0) }
        }

        let vision = unique.filter(isVision)
        let other = unique.filter { !isVision($0) }.sorted()
        let orderedVision = prioritize(models: vision.sorted(), suggested: suggested)
        return deduplicate(orderedVision + other)
    }

    // MARK: - Async fetch

    public static func fetch(provider: String, key: String? = nil, baseURL: String? = nil,
                             allowCleartext: Bool = false, picks: ModelPicks = .shared,
                             send: (URLRequest) async -> (Int?, Data)) async -> Result {
        switch plan(provider: provider, key: key, baseURL: baseURL, allowCleartext: allowCleartext) {
        case .unsupported:
            return suggestedResult(provider: provider, picks: picks)
        case .missingKey(let name):
            return suggestedResult(provider: provider, picks: picks,
                                   note: "Suggested models. Save a \(name) API key below to load available models.")
        case .invalidKey(let issue):
            return suggestedResult(provider: provider, picks: picks,
                                   note: "Suggested models (\(issue))")
        case .disallowedBaseURL:
            return suggestedResult(provider: provider, picks: picks,
                                   note: "Suggested models (custom base URL is not allowed).")
        case .send(let req, let host):
            let (status, data) = await send(req)
            if let code = status, (200..<300).contains(code) {
                let parsed = parse(provider: provider, data: data, picks: picks)
                if !parsed.isEmpty {
                    return Result(models: parsed, source: .live, host: host, note: nil)
                }
                if provider == "Local" {
                    return suggestedResult(provider: provider, picks: picks, host: host,
                                           note: "No models pulled in Ollama yet (\(host)). Showing suggested local models.")
                }
                return suggestedResult(provider: provider, picks: picks, host: host,
                                       note: "No compatible models returned by \(host). Showing suggested models.")
            }
            if provider == "Local", status == nil {
                return suggestedResult(provider: provider, picks: picks, host: host,
                                       note: "Could not reach Ollama at \(host). Showing suggested local models.")
            }
            let detail = KeyCheck.safeErrorDetail(body: data, key: key ?? "")
            let httpPart = status.map { " (HTTP \($0))" } ?? ""
            let detailPart = detail.map { ": \($0)" } ?? ""
            return suggestedResult(provider: provider, picks: picks, host: host,
                                   note: "Could not load models from \(host)\(httpPart)\(detailPart). Showing suggested models.")
        }
    }

    // MARK: - Helpers

    private static func normalizeBaseURL(_ raw: String?) -> String {
        raw?.trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "/")) ?? ""
    }

    private static func trimmedString(_ value: Any?) -> String? {
        guard let s = value as? String else { return nil }
        let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
        return t.isEmpty ? nil : t
    }

    private static func deduplicate(_ items: [String]) -> [String] {
        var seen = Set<String>()
        var out: [String] = []
        for raw in items {
            let item = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !item.isEmpty, seen.insert(item).inserted else { continue }
            out.append(item)
        }
        return out
    }

    private static func prioritize(models: [String], suggested: [String]) -> [String] {
        let unique = deduplicate(models)
        let available = Set(unique)
        var head: [String] = []
        var used = Set<String>()
        for id in suggested where available.contains(id) && used.insert(id).inserted {
            head.append(id)
        }
        let tail = unique.filter { !used.contains($0) }
        return head + tail
    }

    private static func containsAny(_ id: String, terms: [String]) -> Bool {
        let lower = id.lowercased()
        return terms.contains { lower.contains($0) }
    }

    private static let datedSnapshotRegex: NSRegularExpression? = {
        try? NSRegularExpression(pattern: #"-(\d{4}-\d{2}-\d{2}|\d{8}|\d{4})$"#)
    }()

    private static let geminiRevisionRegex: NSRegularExpression? = {
        try? NSRegularExpression(pattern: #"-\d{3}$"#)
    }()

    static func isDatedSnapshot(_ id: String) -> Bool {
        guard let rx = datedSnapshotRegex else { return false }
        let range = NSRange(id.startIndex..., in: id)
        return rx.firstMatch(in: id, range: range) != nil
    }

    private static func isGeminiNumberedRevision(_ id: String) -> Bool {
        guard let rx = geminiRevisionRegex else { return false }
        let range = NSRange(id.startIndex..., in: id)
        return rx.firstMatch(in: id, range: range) != nil
    }
}
