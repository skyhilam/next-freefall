import Foundation
import Testing
@testable import FreefallCore

private let at = "@"
private let syntheticKey = "sk-" + "test" + "Catalog" + "Key123456"
private let syntheticNonASCIIKey = "sk-" + "test" + "\u{2026}" + "12345"

@Suite struct ModelCatalogTests {
    @Test func everyProviderHasSuggestedModelsStartingWithPreselected() {
        for p in BrainLaunch.providers {
            let list = ModelCatalog.suggested(provider: p.name)
            #expect(!list.isEmpty, "\(p.name) should have suggested models")
            #expect(Set(list).count == list.count, "\(p.name) suggested list has duplicates")
            #expect(list.first == ModelChoice.preselectedModel(provider: p.name), "\(p.name) first model mismatch")
        }
        #expect(ModelCatalog.supportsLiveList(provider: "OpenAI"))
        #expect(ModelCatalog.supportsLiveList(provider: "Anthropic"))
        #expect(ModelCatalog.supportsLiveList(provider: "Gemini"))
        #expect(ModelCatalog.supportsLiveList(provider: "OpenRouter"))
        #expect(ModelCatalog.supportsLiveList(provider: "DeepSeek"))
        #expect(ModelCatalog.supportsLiveList(provider: "Local"))
        #expect(!ModelCatalog.supportsLiveList(provider: "Demo"))
        #expect(!ModelCatalog.supportsLiveList(provider: ChatGPTPlan.providerName))
        #expect(!ModelCatalog.supportsLiveList(provider: "Unknown"))
    }

    @Test func requestPlansUseExpectedHeadersEndpointsAndSecurityRules() {
        // Default keyed providers.
        if case .send(let req, let host) = ModelCatalog.plan(provider: "OpenAI", key: "  \(syntheticKey)\n") {
            #expect(host == "api.openai.com")
            #expect(req.url?.absoluteString == "https://api.openai.com/v1/models")
            #expect(req.httpMethod == "GET")
            #expect(req.value(forHTTPHeaderField: "Authorization") == "Bearer \(syntheticKey)")
            #expect(req.value(forHTTPHeaderField: "Accept") == "application/json")
        } else {
            Issue.record("Expected OpenAI .send plan")
        }

        if case .send(let req, let host) = ModelCatalog.plan(provider: "Anthropic", key: syntheticKey) {
            #expect(host == "api.anthropic.com")
            #expect(req.url?.absoluteString == "https://api.anthropic.com/v1/models?limit=100")
            #expect(req.value(forHTTPHeaderField: "x-api-key") == syntheticKey)
            #expect(req.value(forHTTPHeaderField: "anthropic-version") == "2023-06-01")
        } else {
            Issue.record("Expected Anthropic .send plan")
        }

        if case .send(let req, let host) = ModelCatalog.plan(provider: "Gemini", key: syntheticKey) {
            #expect(host == "generativelanguage.googleapis.com")
            #expect(req.url?.absoluteString == "https://generativelanguage.googleapis.com/v1beta/models?pageSize=200")
            #expect(req.value(forHTTPHeaderField: "x-goog-api-key") == syntheticKey)
            #expect(!(req.url?.absoluteString.contains(syntheticKey) ?? true))
        } else {
            Issue.record("Expected Gemini .send plan")
        }

        if case .send(let req, let host) = ModelCatalog.plan(provider: "DeepSeek", key: syntheticKey) {
            #expect(host == "api.deepseek.com")
            #expect(req.url?.absoluteString == "https://api.deepseek.com/models")
            #expect(req.value(forHTTPHeaderField: "Authorization") == "Bearer \(syntheticKey)")
        } else {
            Issue.record("Expected DeepSeek .send plan")
        }

        // Custom gateway uses plain /models path without provider-specific query params.
        if case .send(let req, let host) = ModelCatalog.plan(provider: "Gemini", key: syntheticKey,
                                                             baseURL: "https://gw.example/v1beta/") {
            #expect(host == "gw.example")
            #expect(req.url?.absoluteString == "https://gw.example/v1beta/models")
            #expect(req.value(forHTTPHeaderField: "x-goog-api-key") == syntheticKey)
        } else {
            Issue.record("Expected custom Gemini .send plan")
        }

        if case .send(let req, let host) = ModelCatalog.plan(provider: "Anthropic", key: syntheticKey,
                                                             baseURL: "https://gw.example/v1") {
            #expect(host == "gw.example")
            #expect(req.url?.absoluteString == "https://gw.example/v1/models")
        } else {
            Issue.record("Expected custom Anthropic .send plan")
        }

        // Missing and invalid keys.
        #expect(ModelCatalog.plan(provider: "OpenAI", key: "   ") == .missingKey(provider: "OpenAI"))
        if case .invalidKey(let issue) = ModelCatalog.plan(provider: "OpenAI", key: syntheticNonASCIIKey) {
            #expect(!issue.isEmpty)
            #expect(!issue.contains(syntheticNonASCIIKey))
        } else {
            Issue.record("Expected .invalidKey for non-ASCII key")
        }

        // Disallowed custom base URLs.
        #expect(ModelCatalog.plan(provider: "OpenAI", key: syntheticKey, baseURL: "http://gw.example/v1") == .disallowedBaseURL)
        #expect(ModelCatalog.plan(provider: "OpenAI", key: syntheticKey,
                                  baseURL: "https://user:pass" + at + "gw.example/v1") == .disallowedBaseURL)
        #expect(ModelCatalog.plan(provider: "Local", baseURL: "http://10.0.0.5:11434/v1") == .disallowedBaseURL)

        // OpenRouter default catalog is public and must never send an API key header.
        if case .send(let req, let host) = ModelCatalog.plan(provider: "OpenRouter", key: syntheticKey) {
            #expect(host == "openrouter.ai")
            #expect(req.url?.absoluteString == "https://openrouter.ai/api/v1/models")
            #expect(req.value(forHTTPHeaderField: "Authorization") == nil)
        } else {
            Issue.record("Expected OpenRouter public .send plan")
        }

        // Custom OpenRouter gateway may send Bearer key when valid.
        if case .send(let req, let host) = ModelCatalog.plan(provider: "OpenRouter", key: syntheticKey,
                                                             baseURL: "https://or-gw.example/v1") {
            #expect(host == "or-gw.example")
            #expect(req.url?.absoluteString == "https://or-gw.example/v1/models")
            #expect(req.value(forHTTPHeaderField: "Authorization") == "Bearer \(syntheticKey)")
        } else {
            Issue.record("Expected custom OpenRouter .send plan")
        }

        // Local Ollama defaults to loopback /models with no Authorization header.
        if case .send(let req, let host) = ModelCatalog.plan(provider: "Local", key: syntheticKey) {
            #expect(host == "127.0.0.1")
            #expect(req.url?.absoluteString == "http://127.0.0.1:11434/v1/models")
            #expect(req.value(forHTTPHeaderField: "Authorization") == nil)
        } else {
            Issue.record("Expected Local .send plan")
        }

        if case .send(let req, _) = ModelCatalog.plan(provider: "Local", baseURL: "http://localhost:11434/api/tags") {
            #expect(req.url?.absoluteString == "http://localhost:11434/api/tags")
        } else {
            Issue.record("Expected Local /api/tags .send plan")
        }

        // Unsupported providers.
        #expect(ModelCatalog.plan(provider: "Demo") == .unsupported)
        #expect(ModelCatalog.plan(provider: ChatGPTPlan.providerName) == .unsupported)
    }

    @Test func parsesAndFiltersOpenAIModels() throws {
        let json = """
        {
          "data": [
            {"id": "text-embedding-3-large", "created": 900},
            {"id": "whisper-1", "created": 900},
            {"id": "gpt-4o-transcribe", "created": 900},
            {"id": "tts-1-hd", "created": 900},
            {"id": "dall-e-3", "created": 900},
            {"id": "omni-moderation-latest", "created": 900},
            {"id": "gpt-realtime-2.1", "created": 900},
            {"id": "gpt-4o-audio-preview", "created": 900},
            {"id": "gpt-3.5-turbo", "created": 900},
            {"id": "gpt-3.5-turbo-instruct", "created": 900},
            {"id": "gpt-5-2025-08-07", "created": 500},
            {"id": "gpt-5-mini-2025-08-07", "created": 400},
            {"id": "gpt-custom-new", "created": 300},
            {"id": "gpt-custom-old", "created": 100},
            {"id": "gpt-6.3-astra", "created": 200},
            {"id": "gpt-6-luna", "created": 150}
          ]
        }
        """
        let parsed = ModelCatalog.parse(provider: "OpenAI", data: Data(json.utf8))
        #expect(parsed == [
            "gpt-6-luna",
            "gpt-6.3-astra",
            "gpt-custom-new",
            "gpt-custom-old",
            "gpt-5-2025-08-07",
            "gpt-5-mini-2025-08-07",
        ])

        // Fallback keeps unfiltered models if every returned item would be filtered out.
        let onlyFiltered = Data(#"{"data": [{"id": "text-embedding-3-small"}]}"#.utf8)
        #expect(ModelCatalog.parse(provider: "OpenAI", data: onlyFiltered) == ["text-embedding-3-small"])
    }

    @Test func parsesAndFiltersGeminiModels() {
        let json = """
        {
          "models": [
            {"name": "models/gemini-2.5-flash", "supportedGenerationMethods": ["generateContent"]},
            {"name": "models/gemini-2.5-pro-001", "supportedGenerationMethods": ["generateContent"]},
            {"name": "models/gemini-3.1-flash-lite", "supportedGenerationMethods": ["generateContent"]},
            {"name": "models/gemini-2.0-flash-001", "supportedGenerationMethods": ["generateContent"]},
            {"name": "models/gemini-embedding-001", "supportedGenerationMethods": ["embedContent"]},
            {"name": "models/gemini-2.5-flash-tts", "supportedGenerationMethods": ["generateContent"]},
            {"name": "models/imagen-3.0-generate", "supportedGenerationMethods": ["generateContent"]},
            {"name": "models/veo-2.0-generate", "supportedGenerationMethods": ["generateContent"]},
            {"name": "models/aqa", "supportedGenerationMethods": ["generateContent"]},
            {"name": "models/gemini-2.5-live", "supportedGenerationMethods": ["generateContent"]},
            {"name": "models/no-gen-content", "supportedGenerationMethods": ["embedContent"]},
            {"name": "models/gemini-4-argon", "supportedGenerationMethods": ["generateContent"]}
          ]
        }
        """
        let parsed = ModelCatalog.parse(provider: "Gemini", data: Data(json.utf8))
        #expect(parsed == [
            "gemini-3.1-flash-lite",
            "gemini-2.5-flash",
            "gemini-4-argon",
            "gemini-2.5-pro-001",
            "gemini-2.0-flash-001",
        ])
    }

    @Test func parsesAndFiltersAnthropicOpenRouterDeepSeekAndLocal() {
        // Anthropic preserves API order after suggested models.
        let anthropic = """
        {"data": [
          {"id": "claude-new-top"},
          {"id": "claude-older"},
          {"id": "claude-sonnet-4-6"},
          {"id": "claude-haiku-5-5"},
          {"id": "text-embedding-1"}
        ]}
        """
        #expect(ModelCatalog.parse(provider: "Anthropic", data: Data(anthropic.utf8)) == [
            "claude-haiku-5-5",
            "claude-sonnet-4-6",
            "claude-new-top",
            "claude-older",
        ])

        // OpenRouter filters by image input, text output, and tools parameter when architecture exists.
        let openRouter = """
        {"data": [
          {"id": "vendor/text-only", "architecture": {"input_modalities": ["text"], "output_modalities": ["text"]}, "supported_parameters": ["tools"]},
          {"id": "vendor/no-tools", "architecture": {"input_modalities": ["text", "image"], "output_modalities": ["text"]}, "supported_parameters": ["temperature"]},
          {"id": "vendor/image-out", "architecture": {"input_modalities": ["text", "image"], "output_modalities": ["image"]}, "supported_parameters": ["tools"]},
          {"id": "z-vendor/vision-tools", "architecture": {"input_modalities": ["text", "image"], "output_modalities": ["text"]}, "supported_parameters": ["tools"]},
          {"id": "anthropic/claude-haiku-5.5", "architecture": {"input_modalities": ["text", "image"], "output_modalities": ["text"]}, "supported_parameters": ["tools"]},
          {"id": "a-vendor/vision-tools", "architecture": {"input_modalities": ["text", "image"], "output_modalities": ["text"]}, "supported_parameters": ["tools"]}
        ]}
        """
        #expect(ModelCatalog.parse(provider: "OpenRouter", data: Data(openRouter.utf8)) == [
            "anthropic/claude-haiku-5.5",
            "a-vendor/vision-tools",
            "z-vendor/vision-tools",
        ])

        // OpenRouter falls back to generic filter when architecture field is absent.
        let openRouterSimple = """
        {"data": [{"id": "openai/text-embedding-3-large"}, {"id": "acme/chat-model"}]}
        """
        #expect(ModelCatalog.parse(provider: "OpenRouter", data: Data(openRouterSimple.utf8)) == ["acme/chat-model"])

        // DeepSeek preserves API order after suggested models and drops ASR/embedding entries.
        let deepSeek = """
        {"data": [
          {"id": "deepseek-custom"},
          {"id": "deepseek-asr"},
          {"id": "deepseek-chat"},
          {"id": "deepseek-flash"}
        ]}
        """
        #expect(ModelCatalog.parse(provider: "DeepSeek", data: Data(deepSeek.utf8)) == [
            "deepseek-flash",
            "deepseek-chat",
            "deepseek-custom",
        ])

        // Local supports both OpenAI-compatible data[].id and Ollama /api/tags models[].name, vision first.
        let localCompat = """
        {"data": [{"id": "codellama:7b"}, {"id": "llava:13b"}, {"id": "qwen3-vl:4b-instruct"}, {"id": "alpine:latest"}]}
        """
        #expect(ModelCatalog.parse(provider: "Local", data: Data(localCompat.utf8)) == [
            "qwen3-vl:4b-instruct",
            "llava:13b",
            "alpine:latest",
            "codellama:7b",
        ])

        let localTags = """
        {"models": [{"name": "mistral:7b"}, {"name": "gemma3:12b"}, {"name": "moondream:latest"}]}
        """
        #expect(ModelCatalog.parse(provider: "Local", data: Data(localTags.utf8)) == [
            "gemma3:12b",
            "moondream:latest",
            "mistral:7b",
        ])
    }

    @Test func fetchUsesLiveModelsAndFallsBackWithoutLeakingKeys() async {
        // Live success.
        let okData = Data(#"{"data": [{"id": "gpt-6-luna"}, {"id": "gpt-5-preview"}]}"#.utf8)
        let live = await ModelCatalog.fetch(provider: "OpenAI", key: syntheticKey) { _ in
            (200, okData)
        }
        #expect(live.source == .live)
        #expect(live.host == "api.openai.com")
        #expect(live.models == ["gpt-6-luna", "gpt-5-preview"])
        #expect(live.note == nil)

        // HTTP 401 with echoed synthetic key must redact key in note.
        let errBody = Data(#"{"error": {"message": "Incorrect API key provided: \#(syntheticKey)", "code": "invalid_api_key"}}"#.utf8)
        let refused = await ModelCatalog.fetch(provider: "OpenAI", key: syntheticKey) { _ in
            (401, errBody)
        }
        #expect(refused.source == .suggested)
        #expect(refused.models == ModelCatalog.suggested(provider: "OpenAI"))
        let refusedNote = refused.note ?? ""
        #expect(refusedNote.contains("HTTP 401"))
        #expect(!refusedNote.contains(syntheticKey))

        // Empty 200 falls back to suggested with note.
        let empty = await ModelCatalog.fetch(provider: "OpenAI", key: syntheticKey) { _ in
            (200, Data(#"{"data": []}"#.utf8))
        }
        #expect(empty.source == .suggested)
        #expect(empty.note?.contains("No compatible models") == true)

        // Nil/offline falls back to suggested with note.
        let offline = await ModelCatalog.fetch(provider: "OpenAI", key: syntheticKey) { _ in
            (nil, Data())
        }
        #expect(offline.source == .suggested)
        #expect(offline.note?.contains("api.openai.com") == true)

        // Missing key skips network call and falls back cleanly.
        var calls = 0
        let missing = await ModelCatalog.fetch(provider: "OpenAI", key: "") { _ in
            calls += 1
            return (200, okData)
        }
        #expect(calls == 0)
        #expect(missing.source == .suggested)
        #expect(missing.note?.contains("Save a OpenAI API key") == true)

        // Local offline gets tailored Ollama message.
        let localOffline = await ModelCatalog.fetch(provider: "Local") { _ in (nil, Data()) }
        #expect(localOffline.source == .suggested)
        #expect(localOffline.note?.contains("Ollama") == true)
    }
}
