import Foundation
import Observation

/// Polls Ollama's management endpoints so the popover can show whether the
/// server is reachable, which models are loaded in memory, and what is installed.
@Observable
@MainActor
final class OllamaMonitor {
    private(set) var isOnline = false
    private(set) var version: String?
    private(set) var loadedModels: [LoadedModel] = []
    private(set) var installedModels: [InstalledModel] = []
    private(set) var lastChecked: Date?
    /// When `loadedModels` was last read from `/api/ps`.
    @ObservationIgnored private(set) var loadedCheckedAt: Date?
    private(set) var isRefreshing = false
    private(set) var unloadingModel: String?
    /// Models to keep loaded; set from Settings.
    var keepWarmModels: [String] = []
    /// The model being loaded for keep-warm right now, if any.
    private(set) var warmingModel: String?
    /// Why a keep-warm model could not be loaded, by model name.
    private(set) var warmErrors: [String: String] = [:]
    @ObservationIgnored private var lastWarmAttempt: [String: Date] = [:]

    var baseURL: URL

    private var pollTask: Task<Void, Never>?
    private let session: URLSession

    init(baseURL: URL) {
        self.baseURL = baseURL
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 4
        config.timeoutIntervalForResource = 8
        self.session = URLSession(configuration: config)
    }

    func startPolling(every interval: TimeInterval = 20) {
        pollTask?.cancel()
        pollTask = Task { [weak self] in
            while !Task.isCancelled {
                await self?.refresh()
                try? await Task.sleep(for: .seconds(interval))
            }
        }
    }

    func stopPolling() {
        pollTask?.cancel()
        pollTask = nil
    }

    func refresh() async {
        guard !isRefreshing else { return }
        isRefreshing = true
        defer { isRefreshing = false }

        let base = baseURL
        async let versionResult = Self.fetch(OllamaVersion.self, from: base.appendingPathComponent("api/version"), session: session)
        async let loadedResult = Self.fetch(OllamaModelList<LoadedModel>.self, from: base.appendingPathComponent("api/ps"), session: session)
        async let installedResult = Self.fetch(OllamaModelList<InstalledModel>.self, from: base.appendingPathComponent("api/tags"), session: session)
        let (versionInfo, loaded, installed) = await (versionResult, loadedResult, installedResult)

        isOnline = versionInfo != nil
        version = versionInfo?.version
        loadedModels = loaded?.models ?? []
        loadedCheckedAt = Date()
        installedModels = (installed?.models ?? []).sorted { $0.name < $1.name }
        lastChecked = Date()
        if isOnline { startWarmingIfNeeded() }
    }

    // MARK: - Context windows

    /// Re-reads only `/api/ps`. Cheap enough to run after a request to learn the window it ran
    /// with, which can differ from the last poll when another client changed `num_ctx`.
    func refreshLoadedModels() async {
        let url = baseURL.appendingPathComponent("api/ps")
        guard let loaded = await Self.fetch(OllamaModelList<LoadedModel>.self, from: url, session: session) else { return }
        loadedModels = loaded.models
        loadedCheckedAt = Date()
    }

    /// Context window of a loaded model, matched on the normalised name.
    func contextLength(for model: String) -> Int? {
        let key = ModelName.normalize(model)
        return loadedModels.first { ModelName.normalize($0.name) == key }?.contextLength
    }

    /// Context window per loaded model, keyed by normalised name.
    var loadedContextByModel: [String: Int] {
        var result: [String: Int] = [:]
        for model in loadedModels {
            if let length = model.contextLength { result[ModelName.normalize(model.name)] = length }
        }
        return result
    }

    // MARK: - Keep warm

    /// Starts loading the next kept-warm model that is unloaded or about to unload. Runs in the
    /// background with a long timeout, since loading a large model takes a while, and never
    /// blocks polling.
    private func startWarmingIfNeeded() {
        guard warmingModel == nil,
              let name = KeepWarmPlanner.modelsToWarm(keepWarm: keepWarmModels, loaded: loadedModels,
                                                     lastAttempt: lastWarmAttempt).first
        else { return }
        lastWarmAttempt[name] = Date()
        warmingModel = name
        let base = baseURL
        Task { [weak self] in
            let error = await Self.load(model: name, base: base)
            guard let self else { return }
            self.warmingModel = nil
            self.warmErrors[name] = error
            await self.refresh()
        }
    }

    /// Asks Ollama to load a model and keep it for 30 minutes: a generate request with no prompt.
    /// Goes straight to Ollama, so it is never counted as usage. Returns an error message, or nil.
    nonisolated private static func load(model: String, base: URL) async -> String? {
        var request = URLRequest(url: base.appendingPathComponent("api/generate"))
        request.httpMethod = "POST"
        request.timeoutInterval = 300
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try? JSONSerialization.data(withJSONObject: ["model": model, "keep_alive": "30m"])
        do {
            let (_, response) = try await URLSession.shared.data(for: request)
            guard let http = response as? HTTPURLResponse else { return "No response from Ollama" }
            return (200..<300).contains(http.statusCode) ? nil : "Ollama could not load it (HTTP \(http.statusCode))"
        } catch {
            return error.localizedDescription
        }
    }

    /// Asks Ollama to evict a model from memory immediately (`keep_alive: 0`).
    /// Goes straight to Ollama, not through the proxy, so it is never counted as usage.
    func unload(_ model: LoadedModel) async {
        unloadingModel = model.name
        defer { unloadingModel = nil }
        var request = URLRequest(url: baseURL.appendingPathComponent("api/generate"))
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try? JSONSerialization.data(withJSONObject: ["model": model.name, "keep_alive": 0])
        _ = try? await session.data(for: request)
        await refresh()
    }

    nonisolated private static func fetch<T: Decodable>(_ type: T.Type, from url: URL, session: URLSession) async -> T? {
        guard let (data, response) = try? await session.data(from: url),
              let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode)
        else { return nil }
        return try? JSONDecoder().decode(T.self, from: data)
    }
}
