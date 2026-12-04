import AppKit
import Foundation
import Observation
import ServiceManagement
import SwiftUI
import UniformTypeIdentifiers

@Observable
@MainActor
final class AppViewModel {
    let usageStore: UsageStore
    let settingsStore: SettingsStore
    let monitor: OllamaMonitor
    var proxyServer: ProxyServer

    var isProxyRunning = false
    var proxyStatusMessage: String?
    var isBudgetWarning = false
    var isBudgetExceeded = false
    var blockedRequestCount = 0
    /// Refused requests per source since launch, and the most recent reason.
    var blockedBySource: [String: Int] = [:]
    var lastBlock: BlockEvent?
    /// Sources flagged as stuck in a loop, newest first.
    var runawayAlerts: [RunawayAlert] = []
    /// Requests in flight through the proxy now, and the most at once since launch.
    var inFlightRequests = 0
    var peakInFlight = 0

    var selectedTab: Tab = .overview
    var breakdownMode: BreakdownMode = .byModel
    var breakdownRange: UsageRange = .today

    var launchAtLogin = false
    var launchAtLoginError: String?
    var exportMessage: String?
    /// Set when the usage database could not be opened; history is then kept in memory only.
    var storageError: String?
    var isConfirmingReset = false

    enum BreakdownMode { case byModel, byApp, bySource }

    struct RunawayAlert: Identifiable, Equatable {
        let id = UUID()
        let source: String
        let repeats: Int
        let date: Date
        let paused: Bool
    }

    enum Tab: String, CaseIterable, Identifiable {
        case overview = "Overview"
        case agents = "Agents"
        case models = "Models"
        case activity = "Activity"
        case settings = "Settings"

        var id: String { rawValue }
        var symbol: String {
            switch self {
            case .overview: return "chart.bar.xaxis"
            case .agents:   return "person.3"
            case .models:   return "cpu"
            case .activity: return "list.bullet.rectangle"
            case .settings: return "slider.horizontal.3"
            }
        }
    }

    static let repositoryURL = URL(string: "https://github.com/hansraj316/OllamaBar")!
    static let defaultTargetURL = URL(string: "http://localhost:11434")!

    private let notifier = BudgetNotifier()
    @ObservationIgnored private lazy var gaugeStrip = GaugeStripController()
    @ObservationIgnored private var runawayMonitor = RunawayMonitor()
    @ObservationIgnored private var snapshotTimer: Task<Void, Never>?
    @ObservationIgnored private var updateTimer: Task<Void, Never>?

    /// A newer release on GitHub, shown in the footer. `nil` when up to date or checks are off.
    var availableUpdate: ReleaseInfo?

    var appVersion: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "dev"
    }

    var proxyURLString: String { "http://127.0.0.1:\(settingsStore.settings.proxyPort)" }

    init() {
        let persistence = PersistenceManager()
        var database: UsageDatabase?
        var databaseError: String?
        do {
            database = try UsageDatabase(url: persistence.databaseURL)
        } catch {
            databaseError = "\(error). Usage is kept in memory until OllamaBar restarts."
        }
        let usage = UsageStore(persistence: persistence, database: database)
        let settings = SettingsStore(persistence: persistence)

        self.usageStore = usage
        self.settingsStore = settings

        let target = URL(string: settings.settings.targetURL) ?? Self.defaultTargetURL
        let proxy = ProxyServer(port: settings.settings.proxyPort, targetURL: target)
        self.proxyServer = proxy
        self.monitor = OllamaMonitor(baseURL: target)

        storageError = databaseError
        monitor.keepWarmModels = settings.settings.keepWarmModels
        usage.load()
        refreshLaunchAtLogin()
        setupAndStartProxy(proxy)
        monitor.startPolling()
        syncEdgeGauges()
        startSnapshotTimer()
        startUpdateChecks()
        observeTimeZoneChanges()
    }

    /// Per-day totals are keyed by local midnight. When the time zone changes they are rebuilt
    /// from the database, otherwise today's usage would vanish from the totals (and a hard
    /// budget already reached would lift) until the next launch.
    private func observeTimeZoneChanges() {
        _ = NotificationCenter.default.addObserver(forName: .NSSystemTimeZoneDidChange, object: nil,
                                               queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                NSTimeZone.resetSystemTimeZone()
                tzset()
                self?.usageStore.load()
                self?.refreshBudgetSnapshot()
            }
        }
    }

    /// Per-minute limits depend on a rolling window, so the snapshot the proxy reads has to
    /// age even when no request arrives.
    private func startSnapshotTimer() {
        snapshotTimer?.cancel()
        snapshotTimer = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(5))
                self?.refreshBudgetSnapshot()
            }
        }
    }

    private func setupAndStartProxy(_ proxy: ProxyServer) {
        proxy.onRecord = { [weak self] record in
            guard let self else { return }
            Task { @MainActor in
                let record = await self.attachContextLength(record)
                self.usageStore.append(record)
                self.refreshBudgetSnapshot()
            }
        }

        proxy.onAttempt = { [weak self] attempt in
            guard let self else { return }
            Task { @MainActor in self.checkForRunaway(attempt) }
        }

        proxy.onInFlightChange = { [weak self] count in
            guard let self else { return }
            Task { @MainActor in
                self.inFlightRequests = count
                self.peakInFlight = max(self.peakInFlight, count)
            }
        }

        proxy.onBlocked = { [weak self] event in
            guard let self else { return }
            Task { @MainActor in
                self.blockedRequestCount += 1
                self.blockedBySource[event.source, default: 0] += 1
                self.lastBlock = event
            }
        }

        proxy.onError = { [weak self] error in
            guard let self else { return }
            Task { @MainActor in
                self.isProxyRunning = false
                switch error {
                case .portConflict:
                    self.proxyStatusMessage = "Port \(self.settingsStore.settings.proxyPort) is already in use."
                case .listenerFailed:
                    self.proxyStatusMessage = "The proxy listener stopped unexpectedly."
                }
            }
        }

        proxy.onReady = { [weak self] in
            guard let self else { return }
            Task { @MainActor in
                self.isProxyRunning = true
                self.proxyStatusMessage = nil
            }
        }

        refreshBudgetSnapshot()

        do {
            try proxy.start()
        } catch {
            isProxyRunning = false
            proxyStatusMessage = "Could not open port \(settingsStore.settings.proxyPort): \(error.localizedDescription)"
        }
    }

    func refreshBudgetSnapshot() {
        let s = settingsStore.settings
        let today = usageStore.todayTotalTokens
        proxyServer.budgetSnapshot = BudgetSnapshot(
            dailyBudgetTokens: s.dailyBudgetTokens,
            todayTotalTokens: today,
            budgetMode: s.budgetMode,
            sourceToday: usageStore.rollup(in: .today).bySource.mapValues(\.total),
            sourceLastMinute: usageStore.tokensBySource(since: Date().addingTimeInterval(-60)),
            rules: Dictionary(s.agentRules.map { ($0.name, $0) }, uniquingKeysWith: { _, last in last }),
            paused: Set(s.pausedSources),
            contextGuardTokens: s.contextGuardTokens,
            loadedContext: monitor.loadedContextByModel,
            cloudSpendToday: todayCloudSpend.dollars,
            cloudDailyBudgetDollars: s.cloudDailyBudgetDollars
        )
        let budget = s.dailyBudgetTokens
        isBudgetWarning  = budget > 0 && today >= Int(Double(budget) * 0.8)
        isBudgetExceeded = budget > 0 && today >= budget
        notifier.update(isWarning: isBudgetWarning, isExceeded: isBudgetExceeded,
                        enabled: s.notifyOnBudget, todayTokens: today, budget: budget)
        syncEdgeGauges()
    }

    // MARK: - Edge gauges

    /// Rings for the floating edge strip: today's budget (or pace when no budget is set),
    /// then each of the top three sources' (agents, or apps) share of today's tokens.
    var edgeGauges: [EdgeGauge] {
        let store = usageStore
        var gauges: [EdgeGauge] = []

        if let fraction = budgetFraction {
            gauges.append(EdgeGauge(
                id: "budget", fraction: fraction, color: Theme.usageColor(fraction),
                symbol: "waveform.path.ecg", initial: nil, label: Format.percent(fraction),
                help: "\(Format.compact(store.todayTotalTokens)) of \(Format.compact(settingsStore.settings.dailyBudgetTokens)) daily budget"))
        } else {
            let projected = store.projectedDayTotal ?? 0
            let pace = projected > 0 ? min(1, Double(store.todayTotalTokens) / Double(projected)) : 0
            gauges.append(EdgeGauge(
                id: "pace", fraction: pace, color: Theme.mint,
                symbol: "waveform.path.ecg", initial: nil, label: Format.compact(store.todayTotalTokens),
                help: projected > 0 ? "Tokens today, on pace for \(Format.compact(projected))" : "Tokens today"))
        }

        let total = max(1, store.todayTotalTokens)
        for (index, row) in store.breakdownBySource(in: .today).prefix(3).enumerated() {
            let share = Double(row.tokens.total) / Double(total)
            gauges.append(EdgeGauge(
                id: "app-\(row.name)", fraction: share, color: Theme.shareColor(index),
                symbol: nil, initial: String(row.name.prefix(1)).uppercased(), label: Format.percent(share),
                help: "\(row.name): \(Format.compact(row.tokens.total)) tokens today"))
        }
        return gauges
    }

    func syncEdgeGauges() {
        if settingsStore.settings.showEdgeGauges {
            gaugeStrip.show(viewModel: self)
        } else {
            gaugeStrip.hide()
        }
    }

    /// Fraction of today's budget consumed, clamped to 0...1. `nil` when no budget is set.
    var budgetFraction: Double? {
        let budget = settingsStore.settings.dailyBudgetTokens
        guard budget > 0 else { return nil }
        return min(1.0, Double(usageStore.todayTotalTokens) / Double(budget))
    }

    func resetStats() {
        usageStore.reset()
        blockedRequestCount = 0
        blockedBySource = [:]
        lastBlock = nil
        runawayAlerts = []
        refreshBudgetSnapshot()
    }

    /// Tears down the listener and starts a fresh one on the current settings.
    /// Called from Settings after the port or target changes.
    func restartProxy() {
        proxyServer.stop()
        isProxyRunning = false

        let s = settingsStore.settings
        let target = URL(string: s.targetURL) ?? Self.defaultTargetURL
        let newProxy = ProxyServer(port: s.proxyPort, targetURL: target)
        self.proxyServer = newProxy
        monitor.baseURL = target
        setupAndStartProxy(newProxy)
        Task { await monitor.refresh() }
    }

    // MARK: - Context and performance

    /// Attaches the loaded model's context window, asking Ollama once if the model is not in the
    /// last poll (it often loads during the request that used it).
    private func attachContextLength(_ record: UsageRecord) async -> UsageRecord {
        guard record.contextLength == nil, record.promptTokens > 0 else { return record }
        // A window read before the request finished may be stale: a request with a different
        // `num_ctx` makes Ollama reload the model. Re-read `/api/ps` unless that already happened.
        if let checked = monitor.loadedCheckedAt, checked >= record.timestamp,
           let length = monitor.contextLength(for: record.model) {
            return record.withContextLength(length)
        }
        await monitor.refreshLoadedModels()
        return record.withContextLength(monitor.contextLength(for: record.model))
    }

    /// Standard context sizes offered for the guard.
    static let contextSizes = [8_192, 16_384, 32_768, 65_536, 131_072]

    /// The smallest standard size at least twice `contextLength`, for the one-click fix.
    static func suggestedContext(above contextLength: Int) -> Int {
        contextSizes.first { $0 >= contextLength * 2 } ?? contextSizes.last ?? 131_072
    }

    func setContextGuard(_ tokens: Int) {
        settingsStore.settings.contextGuardTokens = max(0, tokens)
        refreshBudgetSnapshot()
    }

    func isKeptWarm(_ model: String) -> Bool {
        let key = ModelName.normalize(model)
        return settingsStore.settings.keepWarmModels.contains { ModelName.normalize($0) == key }
    }

    func setKeepWarm(_ model: String, _ on: Bool) {
        let key = ModelName.normalize(model)
        var models = settingsStore.settings.keepWarmModels.filter { ModelName.normalize($0) != key }
        if on { models.append(model) }
        settingsStore.settings.keepWarmModels = models
        monitor.keepWarmModels = models
        if on { Task { await monitor.refresh() } }
    }

    // MARK: - Agents

    func isPaused(_ source: String) -> Bool {
        settingsStore.settings.pausedSources.contains(source)
    }

    func pause(_ source: String) {
        guard !isPaused(source) else { return }
        settingsStore.settings.pausedSources.append(source)
        refreshBudgetSnapshot()
    }

    func resume(_ source: String) {
        settingsStore.settings.pausedSources.removeAll { $0 == source }
        runawayAlerts.removeAll { $0.source == source }
        refreshBudgetSnapshot()
    }

    func rule(for source: String) -> AgentRule {
        settingsStore.settings.agentRules.first { $0.name == source } ?? AgentRule(name: source)
    }

    /// Saves a source's limits; a rule with no limits is removed.
    func setRule(_ rule: AgentRule) {
        var rules = settingsStore.settings.agentRules.filter { $0.name != rule.name }
        if rule.hasLimits { rules.append(rule) }
        settingsStore.settings.agentRules = rules.sorted { $0.name < $1.name }
        refreshBudgetSnapshot()
    }

    /// Every source worth listing: today's, plus any with limits, a pause, or an alert.
    var agentSources: [String] {
        var names = Set(usageStore.rollup(in: .today).bySource.keys)
        names.formUnion(settingsStore.settings.agentRules.map(\.name))
        names.formUnion(settingsStore.settings.pausedSources)
        names.formUnion(runawayAlerts.map(\.source))
        let today = usageStore.rollup(in: .today).bySource
        return names.sorted {
            let lhs = today[$0]?.total ?? 0, rhs = today[$1]?.total ?? 0
            return lhs != rhs ? lhs > rhs : $0 < $1
        }
    }

    private func checkForRunaway(_ attempt: RequestAttempt) {
        let action = settingsStore.settings.runawayAction
        guard action != .off,
              let repeats = runawayMonitor.observe(source: attempt.source, fingerprint: attempt.fingerprint,
                                                   at: attempt.date) else { return }
        let pausing = action == .pause
        if pausing { pause(attempt.source) }
        runawayAlerts.insert(RunawayAlert(source: attempt.source, repeats: repeats, date: attempt.date,
                                          paused: pausing), at: 0)
        if runawayAlerts.count > 20 { runawayAlerts.removeLast(runawayAlerts.count - 20) }
        notifier.notifyRunaway(source: attempt.source, repeats: repeats, paused: pausing)
    }

    // MARK: - Notifications

    func setNotifyOnBudget(_ enabled: Bool) {
        settingsStore.settings.notifyOnBudget = enabled
        if enabled { notifier.requestAuthorization() }
    }

    // MARK: - Updates

    /// Checks shortly after launch, then once a day. Only for a real `.app`, so tests and
    /// previews never touch the network.
    private func startUpdateChecks() {
        updateTimer?.cancel()
        guard settingsStore.settings.checkForUpdates, canManageLoginItem else {
            availableUpdate = nil
            return
        }
        updateTimer = Task { [weak self] in
            try? await Task.sleep(for: .seconds(10))
            while !Task.isCancelled {
                await self?.checkForUpdates()
                try? await Task.sleep(for: UpdateChecker.interval)
            }
        }
    }

    func checkForUpdates() async {
        let release = await UpdateChecker.check(currentVersion: appVersion)
        guard settingsStore.settings.checkForUpdates else { return }
        availableUpdate = release
    }

    func setCheckForUpdates(_ enabled: Bool) {
        settingsStore.settings.checkForUpdates = enabled
        startUpdateChecks()
    }

    func openAvailableUpdate() {
        guard let url = availableUpdate?.htmlURL else { return }
        NSWorkspace.shared.open(url)
    }

    // MARK: - Launch at login

    private var canManageLoginItem: Bool { Bundle.main.bundleURL.pathExtension == "app" }

    func refreshLaunchAtLogin() {
        guard canManageLoginItem else { return }
        launchAtLogin = SMAppService.mainApp.status == .enabled
    }

    func setLaunchAtLogin(_ enabled: Bool) {
        guard canManageLoginItem else { return }
        do {
            if enabled {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
            launchAtLoginError = nil
        } catch {
            launchAtLoginError = error.localizedDescription
        }
        refreshLaunchAtLogin()
    }

    // MARK: - Export

    func exportUsage(as format: ExportFormat) {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "ollamabar-usage.\(format.fileExtension)"
        panel.allowedContentTypes = [format == .csv ? UTType.commaSeparatedText : UTType.json]
        panel.canCreateDirectories = true
        NSApp.activate(ignoringOtherApps: true)
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            let records = usageStore.exportRecords()
            try UsageExporter.data(records, format: format).write(to: url, options: .atomic)
            exportMessage = "Saved \(records.count.formatted()) requests to \(url.lastPathComponent)"
        } catch {
            exportMessage = "Export failed: \(error.localizedDescription)"
        }
    }

    func copyProxyURL() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(proxyURLString, forType: .string)
    }

    func openRepository() {
        NSWorkspace.shared.open(Self.repositoryURL)
    }

    // MARK: - Cost helpers
    func cost(prompt: Int, eval: Int) -> Double? {
        let s = settingsStore.settings
        guard s.costPer1kInputTokens > 0 || s.costPer1kOutputTokens > 0 else { return nil }
        return (Double(prompt) / 1000.0) * s.costPer1kInputTokens
             + (Double(eval)   / 1000.0) * s.costPer1kOutputTokens
    }

    var todayCost: Double? { cost(prompt: usageStore.todayPromptTokens, eval: usageStore.todayEvalTokens) }
    var allTimeCost: Double? { cost(prompt: usageStore.allTimePromptTokens, eval: usageStore.allTimeEvalTokens) }

    // MARK: - Local vs cloud

    var cloudPricing: CloudPricing {
        let s = settingsStore.settings
        return CloudPricing(prices: s.cloudPrices, fallback: s.defaultCloudPrice)
    }

    var todayCloudSpend: CloudPricing.Spend { cloudPricing.spend(usageStore.rollup(in: .today).byModel) }
    var monthCloudSpend: CloudPricing.Spend { cloudPricing.spend(usageStore.monthToDateRollup().byModel) }

    /// What today's local tokens would have cost at the comparison price. `nil` if none is set.
    var todayLocalSavings: Double? {
        let local = usageStore.rollup(in: .today).localTokens
        return cost(prompt: local.prompt, eval: local.eval)
    }

    var monthLocalSavings: Double? {
        let local = usageStore.monthToDateRollup().localTokens
        return cost(prompt: local.prompt, eval: local.eval)
    }

    /// Cloud models that appear in history, for the price list.
    var knownCloudModels: [String] {
        let seen = usageStore.allTime.byModel.keys.filter(CloudModels.isCloud)
        let priced = settingsStore.settings.cloudPrices.map(\.model)
        return Array(Set(seen).union(priced)).sorted()
    }

    func cloudPrice(for model: String) -> ModelPrice {
        let key = ModelName.normalize(model)
        return settingsStore.settings.cloudPrices.first { ModelName.normalize($0.model) == key } ?? ModelPrice(model: model)
    }

    func setCloudPrice(_ price: ModelPrice) {
        let key = ModelName.normalize(price.model)
        var prices = settingsStore.settings.cloudPrices.filter { ModelName.normalize($0.model) != key }
        if price.isSet { prices.append(price) }
        settingsStore.settings.cloudPrices = prices.sorted { $0.model < $1.model }
        refreshBudgetSnapshot()
    }

    // MARK: - Efficiency

    var efficiencyLabel: String? {
        guard let score = usageStore.efficiencyScore else { return nil }
        switch score {
        case let s where s > 2.0:  return "Verbose"
        case let s where s >= 1.0: return "Balanced"
        case let s where s >= 0.5: return "Tight"
        default:                   return "Ultra-efficient"
        }
    }
}
