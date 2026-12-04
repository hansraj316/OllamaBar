import SwiftUI

struct OverviewTab: View {
    var body: some View {
        ScrollView {
            VStack(spacing: 10) {
                ContextAlarmCard()
                HeroCard()
                LocalCloudCard()
                StatTiles()
                TrendChartView()
                BreakdownView()
                HeatmapView()
            }
            .padding(14)
        }
    }
}

private struct HeroCard: View {
    @Environment(AppViewModel.self) var vm

    var body: some View {
        let store = vm.usageStore
        let midnight = Calendar.current.startOfDay(for: Date()).addingTimeInterval(86_400)
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Image(systemName: "waveform.path.ecg")
                    .font(.system(size: 13, weight: .bold))
                Text("Usage today")
                    .font(.system(size: 15, weight: .semibold))
                Spacer()
                Text(store.todayTotalTokens.formatted())
                    .font(.system(size: 20, weight: .bold, design: .rounded))
                    .monospacedDigit()
                    .contentTransition(.numericText())
                Text("tokens")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }

            if let fraction = vm.budgetFraction {
                let budget = vm.settingsStore.settings.dailyBudgetTokens
                UsageRow(
                    title: "Daily budget",
                    trailing: "Resets at \(midnight, format: .dateTime.hour().minute())",
                    fraction: fraction,
                    color: Theme.usageColor(fraction),
                    caption: "\(Format.percent(fraction)) used · \(Format.compact(store.todayTotalTokens)) of \(Format.compact(budget))"
                        + (vm.settingsStore.settings.budgetMode == .hard ? " · blocks when full" : "")
                )
            } else {
                let projected = store.projectedDayTotal ?? 0
                let pace = projected > 0 ? min(1, Double(store.todayTotalTokens) / Double(projected)) : 0
                UsageRow(
                    title: "Pace",
                    trailing: "Resets at \(midnight, format: .dateTime.hour().minute())",
                    fraction: pace,
                    color: Theme.mint,
                    caption: projected > 0
                        ? "On track for ~\(Format.compact(projected)) today · no budget set"
                        : "No budget set · add one in Settings to see headroom"
                )
            }

            let peak = max(1, store.peakHourTokensToday)
            UsageRow(
                title: "Last hour",
                trailing: "Rolling 60 min",
                fraction: min(1, Double(store.lastHourTokens) / Double(peak)),
                color: Theme.input,
                caption: "\(Format.compact(store.lastHourTokens)) tokens"
                    + (store.averageTokensPerSecond.map { " · \(Format.rate($0))" } ?? "")
                    + (store.todayVersusYesterday.map { " · \($0 >= 0 ? "up" : "down") \(Format.percent(abs($0))) vs yesterday" } ?? "")
            )

            VStack(alignment: .leading, spacing: 6) {
                SplitBar(prompt: store.todayPromptTokens, eval: store.todayEvalTokens)
                HStack(spacing: 14) {
                    LegendDot(color: Theme.input, label: "Input", value: store.todayPromptTokens)
                    LegendDot(color: Theme.output, label: "Output", value: store.todayEvalTokens)
                    Spacer()
                    Text("\(store.todayRequestCount) requests")
                        .font(.system(size: 10.5))
                        .monospacedDigit()
                        .foregroundStyle(.tertiary)
                }
            }
        }
        .card(padding: 16)
    }
}

/// One labelled bar: title and reset note above, thin bar, caption below.
struct UsageRow: View {
    let title: String
    let trailing: LocalizedStringKey
    let fraction: Double
    let color: Color
    let caption: String

    init(title: String, trailing: LocalizedStringKey, fraction: Double, color: Color, caption: String) {
        self.title = title; self.trailing = trailing; self.fraction = fraction
        self.color = color; self.caption = caption
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(title).font(.system(size: 12, weight: .medium))
                Spacer()
                Text(trailing).font(.system(size: 10.5)).foregroundStyle(.secondary)
            }
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule().fill(Theme.track)
                    Capsule().fill(color)
                        .frame(width: max(fraction > 0 ? 6 : 0, geo.size.width * min(1, fraction)))
                }
            }
            .frame(height: 6)
            .animation(.snappy(duration: 0.35), value: fraction)
            Text(caption).font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(1)
        }
    }
}

/// Tokens run on this Mac versus on Ollama Cloud, with real cloud dollars and what local saved.
private struct LocalCloudCard: View {
    @Environment(AppViewModel.self) var vm

    var body: some View {
        let today = vm.usageStore.rollup(in: .today)
        let month = vm.usageStore.monthToDateRollup()
        let savings = vm.todayLocalSavings
        if month.cloudTokens.total > 0 || savings != nil {
            let todaySpend = vm.todayCloudSpend
            let monthSpend = vm.monthCloudSpend
            let budget = vm.settingsStore.settings.cloudDailyBudgetDollars
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    SectionLabel("Local vs cloud")
                    Spacer()
                    Text("today").font(.system(size: 10.5)).foregroundStyle(.tertiary)
                }
                HStack(spacing: 10) {
                    SplitTile(title: "On this Mac", tokens: today.localTokens.total,
                              detail: savings.map { "saved \(Format.cost($0))" } ?? "no per-token cost",
                              tint: Theme.output)
                    SplitTile(title: "Ollama Cloud", tokens: today.cloudTokens.total,
                              detail: today.cloudTokens.total == 0 ? "none today" : Format.cost(todaySpend.dollars),
                              tint: Theme.input)
                }
                if budget > 0 {
                    let fraction = min(1, todaySpend.dollars / budget)
                    VStack(alignment: .leading, spacing: 4) {
                        GeometryReader { geo in
                            ZStack(alignment: .leading) {
                                Capsule().fill(Theme.track)
                                Capsule().fill(Theme.usageColor(fraction))
                                    .frame(width: max(fraction > 0 ? 5 : 0, geo.size.width * fraction))
                            }
                        }
                        .frame(height: 6)
                        Text("\(Format.cost(todaySpend.dollars)) of \(Format.cost(budget)) daily cloud budget")
                            .font(.system(size: 10.5))
                            .foregroundStyle(.secondary)
                    }
                }
                Text(monthLine(cloud: monthSpend.dollars, cloudTokens: month.cloudTokens.total, saved: vm.monthLocalSavings))
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
                if !monthSpend.unpriced.isEmpty {
                    Text("No price set for \(monthSpend.unpriced.joined(separator: ", ")). Add it in Settings → Ollama Cloud.")
                        .font(.system(size: 10.5))
                        .foregroundStyle(Theme.warning)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .card()
        }
    }

    private func monthLine(cloud: Double, cloudTokens: Int, saved: Double?) -> String {
        var parts = ["This month: \(Format.compact(cloudTokens)) cloud tokens, \(Format.cost(cloud))"]
        if let saved { parts.append("local saved \(Format.cost(saved))") }
        return parts.joined(separator: " · ")
    }
}

private struct SplitTile: View {
    let title: String
    let tokens: Int
    let detail: String
    let tint: Color

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 5) {
                Circle().fill(tint).frame(width: 6, height: 6)
                Text(title.uppercased()).font(.system(size: 9.5, weight: .semibold)).tracking(0.5)
                    .foregroundStyle(.secondary)
            }
            Text(Format.compact(tokens))
                .font(.system(size: 17, weight: .semibold, design: .rounded))
                .monospacedDigit()
            Text(detail)
                .font(.system(size: 10.5))
                .foregroundStyle(.tertiary)
                .lineLimit(1)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Theme.cardFill))
    }
}

/// Shown when today's prompts were likely cut off because they didn't fit the context window.
private struct ContextAlarmCard: View {
    @Environment(AppViewModel.self) var vm

    var body: some View {
        let rows = vm.usageStore.todayTruncations
        if let worst = rows.first {
            let current = vm.settingsStore.settings.contextGuardTokens
            let suggestion = AppViewModel.suggestedContext(above: worst.contextLength)
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                    Image(systemName: "scissors")
                        .font(.system(size: 13, weight: .bold))
                        .foregroundStyle(Theme.danger)
                    Text("Prompts are being cut off")
                        .font(.system(size: 13, weight: .semibold))
                }
                ForEach(rows.prefix(3)) { row in
                    Text("\(row.source) → \(row.model): \(row.truncated) of \(row.requests) requests hit the \(Format.context(row.contextLength)) context limit.")
                        .font(.system(size: 11.5))
                        .fixedSize(horizontal: false, vertical: true)
                }
                Text("Ollama silently drops the start of a prompt that doesn't fit the model's context window, and the client never knows.")
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                if current < suggestion {
                    HStack(alignment: .center, spacing: 8) {
                        Text("Larger windows use more memory; Ollama reloads the model once.")
                            .font(.system(size: 10))
                            .foregroundStyle(.tertiary)
                            .fixedSize(horizontal: false, vertical: true)
                        Spacer(minLength: 4)
                        Button("Raise to \(Format.context(suggestion))") { vm.setContextGuard(suggestion) }
                            .controlSize(.small)
                    }
                } else {
                    Text("Context guard is on at \(Format.context(current)) for native-API requests from now on. Clients on the OpenAI or Anthropic API need OLLAMA_CONTEXT_LENGTH set where Ollama runs.")
                        .font(.system(size: 10))
                        .foregroundStyle(.tertiary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: Theme.radius, style: .continuous).fill(Theme.danger.opacity(0.12)))
            .overlay(RoundedRectangle(cornerRadius: Theme.radius, style: .continuous)
                .strokeBorder(Theme.danger.opacity(0.35), lineWidth: 1))
        }
    }
}

struct SplitBar: View {
    let prompt: Int
    let eval: Int

    var body: some View {
        GeometryReader { geo in
            let total = prompt + eval
            if total == 0 {
                Capsule().fill(Theme.track)
            } else {
                let promptWidth = geo.size.width * CGFloat(prompt) / CGFloat(total)
                HStack(spacing: prompt > 0 && eval > 0 ? 2 : 0) {
                    Capsule().fill(Theme.input).frame(width: promptWidth)
                    Capsule().fill(Theme.output)
                }
            }
        }
        .frame(height: 8)
    }
}

private struct LegendDot: View {
    let color: Color
    let label: String
    let value: Int

    var body: some View {
        HStack(spacing: 5) {
            Circle().fill(color).frame(width: 6, height: 6)
            Text(label).foregroundStyle(.secondary)
            Text(value.formatted()).fontWeight(.medium).monospacedDigit()
        }
        .font(.system(size: 11))
    }
}

private struct StatTiles: View {
    @Environment(AppViewModel.self) var vm

    private let columns = [GridItem(.flexible(), spacing: 10), GridItem(.flexible(), spacing: 10)]

    var body: some View {
        let store = vm.usageStore
        LazyVGrid(columns: columns, spacing: 10) {
            StatTile(
                title: "Burn rate",
                value: store.burnRate.map { Format.compact(Int($0)) + "/hr" } ?? "—",
                detail: store.burnRate == nil ? "Needs two requests today" : "Averaged since midnight",
                symbol: "flame"
            )
            StatTile(
                title: "Projected",
                value: store.projectedDayTotal.map { Format.compact($0) } ?? "—",
                detail: store.projectedDayTotal == nil ? "No pace yet" : "By end of day at this pace",
                symbol: "chart.line.uptrend.xyaxis"
            )
            StatTile(
                title: "Efficiency",
                value: vm.efficiencyLabel ?? "—",
                detail: store.efficiencyScore.map { String(format: "%.1f× output per input token", $0) } ?? "No prompts yet",
                symbol: "scope"
            )
            StatTile(
                title: "Speed",
                value: store.averageTokensPerSecond.map { Format.rate($0) } ?? "—",
                detail: speedDetail(store),
                symbol: "gauge.with.dots.needle.67percent"
            )
            StatTile(
                title: "Cache hits",
                value: store.todayCacheHitRate.map { Format.percent($0) } ?? "—",
                detail: store.todayCacheHitRate == nil
                    ? "Reported by newer Ollama"
                    : "\(Format.compact(store.todayCachedPromptTokens)) prompt tokens reused",
                symbol: "arrow.triangle.2.circlepath"
            )
            StatTile(
                title: "Cold loads",
                value: store.todayHasLoadTimings ? "\(store.todayColdLoadCount)" : "—",
                detail: coldLoadDetail(store),
                symbol: "snowflake"
            )
        }
    }

    private func speedDetail(_ store: UsageStore) -> String {
        guard let latency = store.averageLatencyMs else { return "Measured per response" }
        let average = Format.duration(ms: latency)
        return store.todayHasMeasuredSpeed ? "Excl. load · \(average) avg" : "Avg \(average) per request"
    }

    private func coldLoadDetail(_ store: UsageStore) -> String {
        guard store.todayHasLoadTimings else { return "Native API requests only" }
        guard store.todayColdLoadCount > 0 else { return "Every model was warm" }
        return String(format: "%.1f s loading from disk", store.todayColdLoadSeconds)
    }
}

#Preview {
    OverviewTab()
        .environment(AppViewModel())
        .frame(width: 380)
}
