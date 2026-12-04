import Foundation
import Observation

/// Opt-in local LLM integration (Ollama on localhost only) to enhance daily
/// learning summaries, action items, and ideas while keeping all data on-device.
@MainActor
@Observable
final class LocalLLMService {
    struct EnhancementResult: Sendable {
        var learningSummary: String?
        var actionItems: [String]
        var ideas: [String]
    }

    var isEnabled: Bool {
        didSet { defaults.set(isEnabled, forKey: Keys.enabled) }
    }

    var endpointURLString: String {
        didSet { defaults.set(endpointURLString, forKey: Keys.endpoint) }
    }

    var modelName: String {
        didSet { defaults.set(modelName, forKey: Keys.model) }
    }

    private(set) var availableModels: [String] = []
    private(set) var connectionStatus: String = ""
    private(set) var isTesting = false
    private(set) var lastEnhancedAt: Date?

    private enum Keys {
        static let enabled = "llm.enabled"
        static let endpoint = "llm.endpoint"
        static let model = "llm.model"
    }

    @ObservationIgnored private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        isEnabled = defaults.bool(forKey: Keys.enabled)
        endpointURLString = defaults.string(forKey: Keys.endpoint) ?? "http://127.0.0.1:11434"
        modelName = defaults.string(forKey: Keys.model) ?? "llama3.2"
    }

    /// Strictly restricts requests to loopback addresses so activity summaries
    /// never leave this Mac.
    nonisolated static func validatedLocalEndpoint(_ raw: String) -> URL? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: trimmed),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = url.host?.lowercased(),
              host == "127.0.0.1" || host == "localhost" || host == "::1"
        else { return nil }
        return url
    }

    func testConnection() async {
        guard !isTesting else { return }
        guard let base = Self.validatedLocalEndpoint(endpointURLString) else {
            connectionStatus = "Endpoint must be localhost (127.0.0.1 or localhost)."
            availableModels = []
            return
        }
        isTesting = true
        defer { isTesting = false }

        do {
            let tagsURL = base.appendingPathComponent("api/tags")
            var req = URLRequest(url: tagsURL)
            req.timeoutInterval = 5
            let (data, response) = try await URLSession.shared.data(for: req)
            guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
                connectionStatus = "Server returned an unexpected status."
                return
            }
            struct TagsResponse: Decodable {
                struct Model: Decodable { let name: String }
                let models: [Model]?
            }
            let decoded = try JSONDecoder().decode(TagsResponse.self, from: data)
            let names = (decoded.models ?? []).map(\.name)
            availableModels = names
            if names.isEmpty {
                connectionStatus = "Connected, but no Ollama models are pulled yet."
            } else {
                if !names.contains(modelName), let first = names.first {
                    modelName = first
                }
                connectionStatus = "Connected · \(names.count) model\(names.count == 1 ? "" : "s") available"
            }
        } catch {
            connectionStatus = "Could not reach local Ollama: \(error.localizedDescription)"
            availableModels = []
        }
    }

    /// Generates an enhanced daily summary, action items, and ideas using the
    /// configured local Ollama model. Returns `nil` cleanly if disabled or unreachable.
    func enhance(
        segments: [ActivitySegment],
        contentBySegment: [UUID: ContentArtifact]
    ) async -> EnhancementResult? {
        guard isEnabled,
              !segments.isEmpty,
              let base = Self.validatedLocalEndpoint(endpointURLString)
        else { return nil }
        let model = modelName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !model.isEmpty else { return nil }

        let prompt = Self.buildPrompt(segments: segments, contentBySegment: contentBySegment)
        let result = await Self.callOllama(baseURL: base, model: model, prompt: prompt)
        if result != nil {
            lastEnhancedAt = .now
        }
        return result
    }

    private nonisolated static func buildPrompt(
        segments: [ActivitySegment],
        contentBySegment: [UUID: ContentArtifact]
    ) -> String {
        let top = segments
            .filter { !$0.isIdle }
            .sorted { $0.duration > $1.duration }
            .prefix(25)

        var lines: [String] = []
        for seg in top {
            let mins = max(1, Int(seg.duration / 60))
            var parts = ["\(seg.appName) (\(mins)m, \(seg.category.displayName))"]
            if let domain = seg.domain { parts.append("site:\(domain)") }
            if !seg.windowTitle.isEmpty { parts.append("title:\(String(seg.windowTitle.prefix(90)))") }
            if !seg.notes.isEmpty { parts.append("notes:\(String(seg.notes.prefix(160)))") }
            if let summary = seg.contentSummary ?? contentBySegment[seg.id]?.text.prefix(160).description,
               !summary.isEmpty {
                parts.append("excerpt:\(String(summary.prefix(160)))")
            }
            lines.append("- " + parts.joined(separator: " | "))
        }

        return """
        You are summarizing one day of local Mac activity for the user.
        Respond strictly with a JSON object matching this schema and no extra text:
        {"summary": "2-3 crisp sentences describing what was worked on and learned today.", "actions": ["concise concrete next step"], "ideas": ["concise spark or takeaway"]}

        Keep actions and ideas to at most 4 items each, grounded only in the activity below.

        Activity:
        \(lines.joined(separator: "\n"))
        """
    }

    private nonisolated static func callOllama(
        baseURL: URL,
        model: String,
        prompt: String
    ) async -> EnhancementResult? {
        let url = baseURL.appendingPathComponent("api/generate")
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.timeoutInterval = 25

        struct GenerateRequest: Encodable {
            let model: String
            let prompt: String
            let stream: Bool
            let format: String
        }
        struct GenerateResponse: Decodable {
            let response: String
        }
        struct ParsedOutput: Decodable {
            let summary: String?
            let actions: [String]?
            let ideas: [String]?
        }

        guard let body = try? JSONEncoder().encode(
            GenerateRequest(model: model, prompt: prompt, stream: false, format: "json")
        ) else { return nil }
        req.httpBody = body

        do {
            let (data, response) = try await URLSession.shared.data(for: req)
            guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
                return nil
            }
            let envelope = try JSONDecoder().decode(GenerateResponse.self, from: data)
            guard let jsonData = envelope.response.data(using: .utf8),
                  let parsed = try? JSONDecoder().decode(ParsedOutput.self, from: jsonData)
            else { return nil }

            let summary = parsed.summary?.trimmingCharacters(in: .whitespacesAndNewlines)
            let actions = (parsed.actions ?? [])
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { $0.count >= 4 }
            let ideas = (parsed.ideas ?? [])
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { $0.count >= 4 }
            return EnhancementResult(
                learningSummary: summary?.isEmpty == true ? nil : summary,
                actionItems: Array(actions.prefix(5)),
                ideas: Array(ideas.prefix(5))
            )
        } catch {
            return nil
        }
    }
}
