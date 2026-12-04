import SwiftUI

struct SettingsView: View {
    @Environment(AppViewModel.self) var vm

    var body: some View {
        @Bindable var store = vm.settingsStore
        ScrollView {
            VStack(spacing: 10) {
                SettingsSection("Proxy") {
                    LabeledRow("Port") {
                        TextField("11435", value: $store.settings.proxyPort, format: .number)
                            .textFieldStyle(.roundedBorder)
                            .controlSize(.small)
                            .frame(width: 76)
                    }
                    LabeledRow("Ollama URL") {
                        TextField("http://localhost:11434", text: $store.settings.targetURL)
                            .textFieldStyle(.roundedBorder)
                            .controlSize(.small)
                    }
                    HStack {
                        Text(proxyStatus)
                            .font(.system(size: 10.5))
                            .foregroundStyle(vm.isProxyRunning ? Color.secondary : Theme.danger)
                            .lineLimit(2)
                        Spacer()
                        Button("Apply & restart") { vm.restartProxy() }
                            .controlSize(.small)
                    }
                }

                SettingsSection("Budget") {
                    LabeledRow("Daily cap") {
                        HStack(spacing: 6) {
                            TextField("0 = off", value: $store.settings.dailyBudgetTokens, format: .number)
                                .textFieldStyle(.roundedBorder)
                                .controlSize(.small)
                                .frame(width: 96)
                            Text("tokens").font(.system(size: 11)).foregroundStyle(.secondary)
                        }
                    }
                    LabeledRow("When exceeded") {
                        Picker("", selection: $store.settings.budgetMode) {
                            Text("Warn").tag(BudgetMode.soft)
                            Text("Block").tag(BudgetMode.hard)
                        }
                        .pickerStyle(.segmented)
                        .controlSize(.small)
                        .labelsHidden()
                        .frame(width: 120)
                    }
                    Toggle("Notify me at 80% and 100%", isOn: Binding(
                        get: { store.settings.notifyOnBudget },
                        set: { vm.setNotifyOnBudget($0) }
                    ))
                    .toggleStyle(.switch)
                    .controlSize(.mini)
                    .font(.system(size: 11.5))
                    Text("Block answers generation requests with HTTP 429 once the cap is hit. Listing and pulling models keep working.")
                        .font(.system(size: 10))
                        .foregroundStyle(.tertiary)
                }

                SettingsSection("Context window") {
                    LabeledRow("Context guard") {
                        Picker("", selection: Binding(
                            get: { store.settings.contextGuardTokens },
                            set: { vm.setContextGuard($0) }
                        )) {
                            Text("Off").tag(0)
                            ForEach(AppViewModel.contextSizes, id: \.self) { size in
                                Text(Format.context(size)).tag(size)
                            }
                        }
                        .labelsHidden()
                        .controlSize(.small)
                        .frame(width: 110)
                    }
                    Text("Runs native-API requests (/api/chat, /api/generate) with at least this context window, so long prompts aren't silently cut off. Larger windows use more memory, and Ollama reloads the model once. For OpenAI- or Anthropic-API clients, set OLLAMA_CONTEXT_LENGTH where Ollama runs.")
                        .font(.system(size: 10))
                        .foregroundStyle(.tertiary)
                }

                SettingsSection("Agents") {
                    LabeledRow("Stuck in a loop") {
                        Picker("", selection: $store.settings.runawayAction) {
                            Text("Ignore").tag(RunawayAction.off)
                            Text("Notify").tag(RunawayAction.notify)
                            Text("Pause").tag(RunawayAction.pause)
                        }
                        .pickerStyle(.segmented)
                        .controlSize(.small)
                        .labelsHidden()
                        .frame(width: 170)
                    }
                    Text("An agent counts as stuck when it sends the identical request 5 times within 2 minutes. Pause refuses its generation requests until you resume it in the Agents tab. Per-agent limits are set there too.")
                        .font(.system(size: 10))
                        .foregroundStyle(.tertiary)
                }

                SettingsSection("Ollama Cloud") {
                    LabeledRow("Daily budget") {
                        CurrencyField(value: Binding(
                            get: { store.settings.cloudDailyBudgetDollars },
                            set: { store.settings.cloudDailyBudgetDollars = max(0, $0) }
                        ))
                    }
                    Text("Requests to :cloud models are refused once today's cloud spend reaches this; local models keep working. 0 turns it off.")
                        .font(.system(size: 10))
                        .foregroundStyle(.tertiary)
                    HStack(spacing: 6) {
                        Text("$ per 1M tokens")
                            .frame(maxWidth: .infinity, alignment: .leading)
                        Text("Input").frame(width: 70, alignment: .leading)
                        Text("Output").frame(width: 70, alignment: .leading)
                    }
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(.tertiary)
                    PriceRow(label: "Any cloud model",
                             input: $store.settings.defaultCloudPrice.inputPerMillion,
                             output: $store.settings.defaultCloudPrice.outputPerMillion)
                    ForEach(vm.knownCloudModels, id: \.self) { model in
                        PriceRow(label: model,
                                 input: Binding(get: { vm.cloudPrice(for: model).inputPerMillion },
                                                set: { var p = vm.cloudPrice(for: model); p.inputPerMillion = max(0, $0); vm.setCloudPrice(p) }),
                                 output: Binding(get: { vm.cloudPrice(for: model).outputPerMillion },
                                                 set: { var p = vm.cloudPrice(for: model); p.outputPerMillion = max(0, $0); vm.setCloudPrice(p) }))
                    }
                    Text("OllamaBar ships no price list: enter the rates on your Ollama plan (ollama.com/pricing). A model's own price wins over \"Any cloud model\".")
                        .font(.system(size: 10))
                        .foregroundStyle(.tertiary)
                }

                SettingsSection("Comparison price") {
                    LabeledRow("Per 1M input") {
                        CurrencyField(value: Binding(
                            get: { store.settings.costPer1kInputTokens * 1000 },
                            set: { store.settings.costPer1kInputTokens = max(0, $0) / 1000 }
                        ))
                    }
                    LabeledRow("Per 1M output") {
                        CurrencyField(value: Binding(
                            get: { store.settings.costPer1kOutputTokens * 1000 },
                            set: { store.settings.costPer1kOutputTokens = max(0, $0) / 1000 }
                        ))
                    }
                    Text("What a hosted API would charge. OllamaBar uses it to show what running locally saved you. Leave at zero to hide.")
                        .font(.system(size: 10))
                        .foregroundStyle(.tertiary)
                }

                SettingsSection("General") {
                    Toggle("Launch at login", isOn: Binding(
                        get: { vm.launchAtLogin },
                        set: { vm.setLaunchAtLogin($0) }
                    ))
                    .toggleStyle(.switch)
                    .controlSize(.mini)
                    .font(.system(size: 11.5))
                    if let error = vm.launchAtLoginError {
                        Text(error).font(.system(size: 10)).foregroundStyle(Theme.danger)
                    }
                    Toggle("Show today's tokens in the menu bar", isOn: $store.settings.showTokensInMenuBar)
                        .toggleStyle(.switch)
                        .controlSize(.mini)
                        .font(.system(size: 11.5))
                    Toggle("Edge gauges: floating rings at the screen edge", isOn: $store.settings.showEdgeGauges)
                        .toggleStyle(.switch)
                        .controlSize(.mini)
                        .font(.system(size: 11.5))
                    Text("Rings show today's budget and each app's share of today's tokens. Drag the strip to move it.")
                        .font(.system(size: 10))
                        .foregroundStyle(.tertiary)
                    Toggle("Check GitHub for new versions daily", isOn: Binding(
                        get: { store.settings.checkForUpdates },
                        set: { vm.setCheckForUpdates($0) }
                    ))
                    .toggleStyle(.switch)
                    .controlSize(.mini)
                    .font(.system(size: 11.5))
                }

                SettingsSection("Data") {
                    HStack(spacing: 8) {
                        Button("Export CSV") { vm.exportUsage(as: .csv) }
                        Button("Export JSON") { vm.exportUsage(as: .json) }
                        Spacer()
                        Button("Reset stats", role: .destructive) { vm.isConfirmingReset = true }
                    }
                    .controlSize(.small)
                    if let message = vm.exportMessage {
                        Text(message).font(.system(size: 10)).foregroundStyle(.secondary)
                    }
                    Text("\(vm.usageStore.storedRequestCount.formatted()) requests stored in a local database in Application Support.")
                        .font(.system(size: 10))
                        .foregroundStyle(.tertiary)
                    if let error = vm.storageError {
                        Text(error).font(.system(size: 10)).foregroundStyle(Theme.danger)
                    }
                }
            }
            .padding(14)
        }
        .onChange(of: store.settings) { vm.refreshBudgetSnapshot() }
        .alert("Reset all usage data?", isPresented: Binding(
            get: { vm.isConfirmingReset },
            set: { vm.isConfirmingReset = $0 }
        )) {
            Button("Reset", role: .destructive) { vm.resetStats() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This deletes every recorded request. Settings are kept.")
        }
    }

    private var proxyStatus: String {
        if let message = vm.proxyStatusMessage { return message }
        return vm.isProxyRunning
            ? "Listening on \(vm.proxyURLString)"
            : "Proxy is not running."
    }
}

private struct SettingsSection<Content: View>: View {
    let title: String
    @ViewBuilder let content: Content

    init(_ title: String, @ViewBuilder content: () -> Content) {
        self.title = title
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            SectionLabel(title)
            content
        }
        .card()
    }
}

private struct LabeledRow<Content: View>: View {
    let label: String
    @ViewBuilder let content: Content

    init(_ label: String, @ViewBuilder content: () -> Content) {
        self.label = label
        self.content = content()
    }

    var body: some View {
        HStack(spacing: 8) {
            Text(label)
                .font(.system(size: 11.5))
                .frame(width: 100, alignment: .leading)
            content
            Spacer(minLength: 0)
        }
    }
}

private struct PriceRow: View {
    let label: String
    @Binding var input: Double
    @Binding var output: Double

    var body: some View {
        HStack(spacing: 6) {
            Text(label)
                .font(.system(size: 11.5))
                .lineLimit(1)
                .truncationMode(.middle)
                .frame(maxWidth: .infinity, alignment: .leading)
            TextField("0", value: $input, format: .number)
                .textFieldStyle(.roundedBorder)
                .controlSize(.small)
                .frame(width: 70)
            TextField("0", value: $output, format: .number)
                .textFieldStyle(.roundedBorder)
                .controlSize(.small)
                .frame(width: 70)
        }
    }
}

private struct CurrencyField: View {
    @Binding var value: Double

    var body: some View {
        HStack(spacing: 4) {
            Text("$").font(.system(size: 11)).foregroundStyle(.secondary)
            TextField("0.00", value: $value, format: .number)
                .textFieldStyle(.roundedBorder)
                .controlSize(.small)
                .frame(width: 76)
        }
    }
}

#Preview {
    SettingsView()
        .environment(AppViewModel())
        .frame(width: 380, height: 600)
}
