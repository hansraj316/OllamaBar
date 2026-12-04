import CryptoKit
import Foundation

/// What OllamaBar learns from a request before forwarding it.
struct RequestInfo: Equatable {
    /// The agent the request named, if any. See `RequestInspector.agent(from:)`.
    var agent: String?
    /// The `model` field of the request body.
    var model: String?
    /// Whether the client asked for a streamed response.
    var stream: Bool
    /// A rough prompt size: characters of prompt text, system text and tool definitions / 4.
    var estimatedPromptTokens: Int?
    /// First 16 hex digits of the body's SHA-256. Identical requests share it.
    var fingerprint: String?
    /// The request already sets `options.num_ctx`.
    var setsContextLength: Bool
    /// The `options.num_ctx` the request sets, when it is a number.
    var contextLength: Int? = nil
}

/// Reads agent identity from headers and a few facts from the JSON body. Never fails:
/// a body that isn't JSON just yields fewer facts.
enum RequestInspector {
    /// API keys starting with this name an agent. Ollama ignores API keys, so any client that
    /// lets you set one can say who it is: a key of `ob-aditya` names the agent "aditya".
    static let agentKeyPrefix = "ob-"
    static let agentHeader = "x-ollamabar-agent"
    static let maxAgentNameLength = 40

    static func inspect(headers: [(name: String, value: String)], body: Data, path: String) -> RequestInfo {
        let json = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any]
        let cleanPath = path.split(separator: "?", maxSplits: 1).first.map(String.init) ?? path
        let options = json?["options"] as? [String: Any]
        return RequestInfo(
            agent: agent(from: headers),
            model: json?["model"] as? String,
            stream: (json?["stream"] as? Bool) ?? streamsByDefault(path: cleanPath),
            estimatedPromptTokens: json.flatMap(estimatePromptTokens),
            fingerprint: body.isEmpty ? nil : fingerprint(of: body),
            setsContextLength: options?["num_ctx"] != nil,
            contextLength: (options?["num_ctx"] as? NSNumber)?.intValue
        )
    }

    /// The agent named by the `X-OllamaBar-Agent` header, or by an `ob-` API key in
    /// `Authorization: Bearer …` or `x-api-key`. Any other key is ignored and never stored, so a
    /// real secret sent by mistake does not end up in the usage log.
    static func agent(from headers: [(name: String, value: String)]) -> String? {
        var fromKey: String?
        for header in headers {
            let name = header.name.lowercased()
            let value = header.value.trimmingCharacters(in: .whitespaces)
            if name == agentHeader, let agent = sanitize(value) {
                return agent
            }
            guard fromKey == nil else { continue }
            var key: String?
            if name == "authorization" {
                let parts = value.split(separator: " ", maxSplits: 1)
                if parts.count == 2, parts[0].lowercased() == "bearer" { key = String(parts[1]) }
            } else if name == "x-api-key" {
                key = value
            }
            if let key, key.lowercased().hasPrefix(agentKeyPrefix) {
                fromKey = sanitize(String(key.dropFirst(agentKeyPrefix.count)))
            }
        }
        return fromKey
    }

    /// Letters, digits, `.`, `_` and `-` only, at most `maxAgentNameLength` characters.
    static func sanitize(_ raw: String) -> String? {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "._-"))
        let cleaned = String(raw.unicodeScalars.filter { allowed.contains($0) && $0.isASCII })
        let trimmed = String(cleaned.prefix(maxAgentNameLength))
        return trimmed.isEmpty ? nil : trimmed
    }

    /// Ollama's native generation endpoints stream unless told not to; the OpenAI- and
    /// Anthropic-compatible ones only stream when asked.
    static func streamsByDefault(path: String) -> Bool {
        path == "/api/generate" || path == "/api/chat"
    }

    static func fingerprint(of body: Data) -> String {
        SHA256.hash(data: body).prefix(8).map { String(format: "%02x", $0) }.joined()
    }

    /// About four characters per token, the usual rule of thumb for English and code.
    /// Images are skipped: they are not text and their base64 size says nothing about tokens.
    static func estimatePromptTokens(_ json: [String: Any]) -> Int? {
        var characters = 0
        for key in ["prompt", "system", "suffix", "instructions"] {
            if let text = json[key] as? String { characters += text.count }
        }
        if let messages = json["messages"] as? [Any] {
            characters += messages.reduce(0) { $0 + textLength(of: $1) }
        }
        if let input = json["input"] {
            characters += textLength(of: input)
        }
        if let tools = json["tools"], JSONSerialization.isValidJSONObject(tools),
           let data = try? JSONSerialization.data(withJSONObject: tools) {
            characters += data.count
        }
        guard characters > 0 else { return nil }
        return (characters + 3) / 4
    }

    /// Text characters in a message, content part, or list of either.
    private static func textLength(of value: Any) -> Int {
        switch value {
        case let text as String:
            return text.count
        case let list as [Any]:
            return list.reduce(0) { $0 + textLength(of: $1) }
        case let object as [String: Any]:
            var total = 0
            for key in ["content", "text", "thinking", "input", "output"] {
                if let nested = object[key] { total += textLength(of: nested) }
            }
            if let calls = object["tool_calls"], JSONSerialization.isValidJSONObject(calls),
               let data = try? JSONSerialization.data(withJSONObject: calls) {
                total += data.count
            }
            return total
        default:
            return 0
        }
    }
}
