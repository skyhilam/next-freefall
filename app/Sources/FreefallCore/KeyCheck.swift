import Foundation

/// Checks a pasted API key before it is saved to the Keychain: one free
/// request that lists models or describes the key. No screenshot, no prompt,
/// nothing billed. The request goes where the brain will send that key: the
/// company's own API, or the base URL the user set for it (a gateway or a
/// proxy, `FREEFALL_<VENDOR>_BASE_URL` or `[base_urls]` in the brain's
/// config). A base URL the brain itself would refuse never gets the key; the
/// key is then saved without a check and shown as not verified, so a gateway
/// user can always finish setup.
public enum KeyCheck {
    public enum Verdict: Equatable, Sendable {
        /// The company (or the gateway) accepted the key.
        case valid
        /// The company accepted the key but is limiting it (quota or rate).
        case limited
        /// The company refused the key.
        case refused
        /// No answer we can trust (offline, a server error): the user decides.
        case unreachable
        /// Saved without a check: a custom base URL that was not checked, or
        /// a gateway that gave no usable answer.
        case notVerified

        /// Whether to save without asking again.
        public var saves: Bool { self == .valid || self == .limited || self == .notVerified }

        public var message: String {
            switch self {
            case .valid: return "Key checked and saved in the Keychain."
            case .limited: return "Key accepted and saved, but the company says it is over its limit or out of credit."
            case .refused: return "The company refused this key. Check it and paste it again."
            case .unreachable: return "Could not check the key (no connection?). Save it anyway, or try again."
            case .notVerified: return "Saved in the Keychain, not verified: your custom base URL could not confirm the key."
            }
        }
    }

    /// The brain's vendor and default base URL for a provider (src/freefall/config.py
    /// DEFAULT_BASE_URLS), the check's path under it and the key's header.
    struct Route {
        let vendor: String
        let base: String
        let path: String
        let headers: (String) -> [String: String]
    }

    static func route(_ provider: String) -> Route? {
        let bearer: (String) -> [String: String] = { ["Authorization": "Bearer \($0)"] }
        switch provider {
        case "OpenAI": return Route(vendor: "openai", base: "https://api.openai.com/v1", path: "/models", headers: bearer)
        case "Anthropic":
            return Route(vendor: "anthropic", base: "https://api.anthropic.com/v1", path: "/models",
                         headers: { ["x-api-key": $0, "anthropic-version": "2023-06-01"] })
        case "Gemini":
            return Route(vendor: "gemini", base: "https://generativelanguage.googleapis.com/v1beta", path: "/models",
                         headers: { ["x-goog-api-key": $0] })
        case "OpenRouter": return Route(vendor: "openrouter", base: "https://openrouter.ai/api/v1", path: "/key", headers: bearer)
        case "DeepSeek": return Route(vendor: "deepseek", base: "https://api.deepseek.com", path: "/models", headers: bearer)
        default: return nil
        }
    }

    /// The brain's vendor name for a provider (`openai`, `anthropic` ...), nil without a key check.
    public static func vendor(provider: String) -> String? { route(provider)?.vendor }

    /// The provider display name corresponding to a Keychain account env var name (e.g. `OPENAI_API_KEY` -> `OpenAI`).
    public static func provider(forAccount account: String) -> String? {
        BrainLaunch.providers.first { $0.keyAccount == account }?.name
    }

    /// The base URL the key check and brain will target (company API or an allowed custom base URL).
    public static func endpoint(provider: String, baseURL: String? = nil, allowCleartext: Bool = false) -> String? {
        guard let r = route(provider) else { return nil }
        let custom = baseURL?.trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "/")) ?? ""
        if !custom.isEmpty && custom != r.base && brainAllows(baseURL: custom, allowCleartext: allowCleartext) {
            return custom
        }
        return r.base
    }

    /// Detailed result of checking an API key (never contains the key value).
    public struct Outcome: Equatable, Sendable {
        public let verdict: Verdict
        public let status: Int?
        public let host: String?
        public let detail: String?

        public init(verdict: Verdict, status: Int? = nil, host: String? = nil, detail: String? = nil) {
            self.verdict = verdict
            self.status = status
            self.host = host
            self.detail = detail
        }

        public func summary(saved: Bool) -> String {
            let hostLabel = host ?? "the provider"
            let httpPart = status.map { " (HTTP \($0))" } ?? ""
            let detailPart = detail.map { ": \($0)" } ?? ""
            switch verdict {
            case .valid:
                return saved
                    ? "Key verified (\(hostLabel)) and saved in the Keychain."
                    : "Saved key works (\(hostLabel))."
            case .limited:
                return saved
                    ? "Key accepted and saved (\(hostLabel)\(httpPart)), but over limit or out of credit\(detailPart)."
                    : "Saved key is accepted (\(hostLabel)\(httpPart)), but over limit or out of credit\(detailPart)."
            case .refused:
                if status != nil {
                    return "Refused by \(hostLabel)\(httpPart)\(detailPart)."
                }
                return detail ?? verdict.message
            case .unreachable:
                guard host != nil else { return verdict.message }
                return "Could not verify with \(hostLabel)\(httpPart)\(detailPart)."
            case .notVerified:
                return saved
                    ? verdict.message
                    : "Could not verify on your custom base URL (\(hostLabel))."
            }
        }
    }

    /// Extracts a scrubbed, one-line error message from a JSON error response body; nil for non-JSON or empty text.
    public static func safeErrorDetail(body: Data, key: String = "", limit: Int = 180) -> String? {
        guard !body.isEmpty,
              let root = try? JSONSerialization.jsonObject(with: body) else { return nil }
        let top: [String: Any]?
        if let dict = root as? [String: Any] {
            top = dict
        } else if let list = root as? [[String: Any]] {
            top = list.first
        } else {
            return nil
        }
        guard let top else { return nil }
        let err: [String: Any]
        if let nested = top["error"] as? [String: Any] {
            err = nested
        } else if let list = top["error"] as? [[String: Any]], let first = list.first {
            err = (first["error"] as? [String: Any]) ?? first
        } else {
            err = top
        }
        func nonEmptyString(_ value: Any?) -> String? {
            if let s = value as? String {
                let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
                return t.isEmpty ? nil : t
            }
            if let n = value as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID() {
                return n.stringValue
            }
            return nil
        }
        guard var text = nonEmptyString(err["message"])
            ?? nonEmptyString(err["type"])
            ?? nonEmptyString(err["status"]) else { return nil }
        if let code = nonEmptyString(err["code"]) ?? nonEmptyString(err["status"]), !text.contains(code) {
            text = "\(text) (\(code))"
        }
        let trimmedKey = key.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmedKey.count >= 6 {
            text = text.replacingOccurrences(of: trimmedKey, with: "[redacted]")
        }
        let patterns: [(String, String)] = [
            (#"\b(Bearer|Basic)\s+[A-Za-z0-9._~+/=\-*•●·…]{6,}"#, "$1 [redacted]"),
            (#"\bsk-[A-Za-z0-9_\-*•●·…]{8,}"#, "[redacted]"),
            (#"\bvck_[A-Za-z0-9_\-*•●·…]{16,}"#, "[redacted]"),
            (#"\bAIza[0-9A-Za-z_\-*•●·…]{30,}"#, "[redacted]"),
        ]
        for (pattern, repl) in patterns {
            if let rx = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) {
                let range = NSRange(text.startIndex..., in: text)
                text = rx.stringByReplacingMatches(in: text, range: range, withTemplate: repl)
            }
        }
        let singleLine = text.components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        guard !singleLine.isEmpty else { return nil }
        return String(singleLine.prefix(limit))
    }

    /// Would the brain send keys to this base URL? The same rule as
    /// `check_base_url` in src/freefall/config.py: http or https with a
    /// host, no credentials in the URL, and cleartext http only to this Mac
    /// (or with FREEFALL_ALLOW_CLEARTEXT_BASE_URL=1).
    public static func brainAllows(baseURL: String, allowCleartext: Bool = false) -> Bool {
        guard let c = URLComponents(string: baseURL), let scheme = c.scheme?.lowercased(),
              let host = c.host, !host.isEmpty, c.user == nil, c.password == nil,
              !(c.percentEncodedHost ?? "").contains("@") else { return false }
        switch scheme {
        case "https": return true
        case "http": return allowCleartext || Disclosure.isLoopback(host: host.hasSuffix(".") ? String(host.dropLast()) : host)
        default: return false
        }
    }

    /// What a check does for this provider and base URL.
    public enum Plan: Equatable {
        /// Send this request (to the company, or to an allowed custom base URL).
        case send(URLRequest, custom: Bool)
        /// Save without sending the key anywhere: a custom base URL the brain would refuse.
        case saveUnchecked
        /// Nothing to check (no key, or a provider without a key).
        case none
    }

    /// Format problem with a pasted API key, or nil when empty or valid printable ASCII token.
    /// Never echoes the key value.
    public static func keyIssue(_ raw: String) -> String? {
        let k = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !k.isEmpty else { return nil }
        if !k.unicodeScalars.allSatisfy(\.isASCII) {
            return "API keys must use plain ASCII characters only (no masked dots, ellipsis, or smart quotes)."
        }
        if k.unicodeScalars.contains(where: { $0.value <= 0x20 || $0.value == 0x7F }) {
            return "API keys cannot contain spaces or control characters (paste the key token only)."
        }
        return nil
    }

    /// `baseURL`: the custom base URL the brain will use for this provider,
    /// nil or empty for the company's own API.
    public static func plan(provider: String, key: String, baseURL: String? = nil,
                            allowCleartext: Bool = false) -> Plan {
        let k = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !k.isEmpty, keyIssue(k) == nil, let r = route(provider) else { return .none }
        let custom = baseURL?.trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "/")) ?? ""
        let isCustom = !custom.isEmpty && custom != r.base
        if isCustom && !brainAllows(baseURL: custom, allowCleartext: allowCleartext) { return .saveUnchecked }
        guard let url = URL(string: (isCustom ? custom : r.base) + r.path) else { return .saveUnchecked }
        var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 10)
        req.httpMethod = "GET"
        for (h, v) in r.headers(k) { req.setValue(v, forHTTPHeaderField: h) }
        return .send(req, custom: isCustom)
    }

    /// The check request for a provider's own API (BrainLaunch provider name),
    /// nil when it has no key to check.
    public static func request(provider: String, key: String) -> URLRequest? {
        if case .send(let r, _) = plan(provider: provider, key: key) { return r }
        return nil
    }

    /// The HTTP status of the check -> a verdict. nil = no response at all.
    /// A custom base URL that gives no usable answer (a gateway without a
    /// models list, a server error, no connection) saves the key as not
    /// verified instead of blocking setup; a refusal is still a refusal.
    public static func verdict(status: Int?, custom: Bool = false) -> Verdict {
        guard let status else { return custom ? .notVerified : .unreachable }
        switch status {
        case 200..<300: return .valid
        case 401, 403: return .refused
        case 402, 429: return .limited
        case 400 where !custom: return .refused  // Gemini answers 400 API_KEY_INVALID
        default: return custom ? .notVerified : .unreachable
        }
    }

    /// Runs the check. `send` is the network (URLSession in the app, a stub in tests).
    public static func check(provider: String, key: String, baseURL: String? = nil, allowCleartext: Bool = false,
                             send: (URLRequest) async -> Int?) async -> Verdict {
        switch plan(provider: provider, key: key, baseURL: baseURL, allowCleartext: allowCleartext) {
        case .none: return .unreachable
        case .saveUnchecked: return .notVerified
        case .send(let r, let custom): return verdict(status: await send(r), custom: custom)
        }
    }

    /// Runs the check and returns HTTP status, host, and scrubbed JSON error detail.
    public static func inspect(provider: String, key: String, baseURL: String? = nil, allowCleartext: Bool = false,
                               send: (URLRequest) async -> (Int?, Data)) async -> Outcome {
        let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
        if let issue = keyIssue(trimmed) {
            return Outcome(verdict: .refused, detail: issue)
        }
        switch plan(provider: provider, key: trimmed, baseURL: baseURL, allowCleartext: allowCleartext) {
        case .none:
            return Outcome(verdict: .unreachable)
        case .saveUnchecked:
            return Outcome(verdict: .notVerified, host: URLComponents(string: baseURL ?? "")?.host)
        case .send(let req, let custom):
            let (status, data) = await send(req)
            let v = verdict(status: status, custom: custom)
            let detail = (v == .valid) ? nil : safeErrorDetail(body: data, key: trimmed)
            return Outcome(verdict: v, status: status, host: req.url?.host, detail: detail)
        }
    }
}
