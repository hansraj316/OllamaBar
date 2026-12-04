import Foundation

/// Raises the context window of native generation requests so long prompts are not silently
/// truncated.
///
/// Ollama reloads a model whenever a request asks for a different `num_ctx` than the one it
/// is loaded with. So once the guard is on it sets the same value on every native request,
/// never smaller than what the model is already loaded with, which avoids reload churn.
enum ContextGuard {
    /// Only Ollama's native API takes `options.num_ctx`; the compatible APIs have no equivalent.
    static let paths: Set<String> = ["/api/chat", "/api/generate"]

    /// The context window to request: the guard, or the model's current window if larger.
    static func targetContext(guardTokens: Int, loadedContext: Int?) -> Int {
        max(guardTokens, loadedContext ?? 0)
    }

    /// The body with `options.num_ctx` added, or `nil` to forward it unchanged: the guard is off,
    /// this isn't a native generation request, the body isn't a JSON object, or the client
    /// already chose a context size.
    static func apply(to body: Data, method: String, path: String, guardTokens: Int, loadedContext: Int?) -> Data? {
        guard guardTokens > 0, method.uppercased() == "POST" else { return nil }
        let cleanPath = path.split(separator: "?", maxSplits: 1).first.map(String.init) ?? path
        guard paths.contains(cleanPath),
              var json = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] else { return nil }
        var options = json["options"] as? [String: Any] ?? [:]
        guard options["num_ctx"] == nil else { return nil }
        options["num_ctx"] = targetContext(guardTokens: guardTokens, loadedContext: loadedContext)
        json["options"] = options
        return try? JSONSerialization.data(withJSONObject: json)
    }
}

/// Decides which "keep warm" models to load now, so the next request skips the cold start.
enum KeepWarmPlanner {
    /// Reload a kept-warm model once it has less than this long left before Ollama unloads it.
    static let refreshMargin: TimeInterval = 5 * 60
    /// Never ask about the same model more often than this.
    static let minimumInterval: TimeInterval = 120

    static func modelsToWarm(keepWarm: [String], loaded: [LoadedModel], lastAttempt: [String: Date],
                             now: Date = Date()) -> [String] {
        keepWarm.filter { name in
            if let last = lastAttempt[name], now.timeIntervalSince(last) < minimumInterval { return false }
            let key = ModelName.normalize(name)
            guard let model = loaded.first(where: { ModelName.normalize($0.name) == key }) else { return true }
            guard let expires = model.expiresAt else { return false }
            return expires.timeIntervalSince(now) < refreshMargin
        }
    }
}
