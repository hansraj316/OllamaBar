import AppKit
import SwiftUI

/// Per-source usage and controls. A source is a named agent, or the client app for requests
/// that name none.
struct AgentsTab: View {
    @Environment(AppViewModel.self) var vm
    @State private var editing: String?

    var body: some View {
        let sources = vm.agentSources
        ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                if let alert = vm.runawayAlerts.first {
                    RunawayBanner(alert: alert)
                }

                HStack {
                    SectionLabel("Today by agent")
                    Spacer()
                    if vm.blockedRequestCount > 0 {
                        Chip(text: "\(vm.blockedRequestCount) refused", tint: Theme.danger)
                    }
                }
                .padding(.horizontal, 2)

                if sources.isEmpty {
                    EmptyHint(text: "No requests today. Each agent or app that calls Ollama through the proxy shows up here.")
                        .card()
                } else {
                    ForEach(sources, id: \.self) { source in
                        AgentRow(source: source, isEditing: editing == source) {
                            withAnimation(.snappy(duration: 0.2)) {
                                editing = editing == source ? nil : source
                            }
                        }
                    }
                }

                NamingHint()
            }
            .padding(14)
        }
    }
}

private struct AgentRow: View {
    @Environment(AppViewModel.self) var vm
    let source: String
    let isEditing: Bool
    let toggleEditing: () -> Void

    /// Re-renders every few seconds so the last-minute rate ages out like the proxy's window does,
    /// even when no new request arrives.
    var body: some View {
        TimelineView(.periodic(from: .now, by: 5)) { context in
            row(now: context.date)
        }
    }

    @ViewBuilder
    private func row(now: Date) -> some View {
        let today = vm.usageStore.rollup(in: .today).bySource[source]?.total ?? 0
        let lastMinute = vm.usageStore.tokensBySource(since: now.addingTimeInterval(-60))[source] ?? 0
        let rule = vm.rule(for: source)
        let paused = vm.isPaused(source)
        let isAgent = vm.usageStore.namedAgents.contains(source)

        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Text(source)
                    .font(.system(size: 12.5, weight: .semibold))
                    .lineLimit(1)
                    .truncationMode(.middle)
                Chip(text: isAgent ? "agent" : "app", tint: isAgent ? Theme.input : .secondary)
                if paused { Chip(text: "paused", tint: Theme.danger) }
                if let refused = vm.blockedBySource[source], refused > 0 {
                    Chip(text: "\(refused) refused", tint: Theme.warning)
                }
                Spacer(minLength: 4)
                Text(Format.compact(today))
                    .font(.system(size: 12.5, weight: .semibold, design: .rounded))
                    .monospacedDigit()
            }

            if rule.dailyTokenLimit > 0 {
                let fraction = min(1, Double(today) / Double(rule.dailyTokenLimit))
                VStack(alignment: .leading, spacing: 4) {
                    GeometryReader { geo in
                        ZStack(alignment: .leading) {
                            Capsule().fill(Theme.track)
                            Capsule().fill(Theme.usageColor(fraction))
                                .frame(width: max(fraction > 0 ? 5 : 0, geo.size.width * fraction))
                        }
                    }
                    .frame(height: 5)
                    Text("\(Format.percent(fraction)) of \(Format.compact(rule.dailyTokenLimit)) daily limit")
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary)
                }
            }

            HStack(spacing: 8) {
                Text(rateText(lastMinute: lastMinute, rule: rule))
                    .font(.system(size: 10.5))
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                Spacer()
                Button(isEditing ? "Done" : "Limits", action: toggleEditing)
                    .controlSize(.small)
                Button(paused ? "Resume" : "Pause") {
                    if paused { vm.resume(source) } else { vm.pause(source) }
                }
                .controlSize(.small)
                .help(paused ? "Let \(source) use Ollama again"
                             : "Refuse \(source)'s generation requests until you resume it")
            }

            if isEditing {
                LimitsEditor(rule: rule)
            }
        }
        .card(padding: 12)
    }

    private func rateText(lastMinute: Int, rule: AgentRule) -> String {
        var text = "\(Format.compact(lastMinute)) tokens in the last minute"
        if rule.tokensPerMinute > 0 { text += " · limit \(Format.compact(rule.tokensPerMinute))/min" }
        return text
    }
}

private struct LimitsEditor: View {
    @Environment(AppViewModel.self) var vm
    @State private var daily: Int
    @State private var perMinute: Int
    private let name: String

    init(rule: AgentRule) {
        name = rule.name
        _daily = State(initialValue: rule.dailyTokenLimit)
        _perMinute = State(initialValue: rule.tokensPerMinute)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            limitRow("Tokens per day", value: $daily)
            limitRow("Tokens per minute", value: $perMinute)
            HStack {
                Text("0 means no limit. Over a limit, generation requests get HTTP 429 with Retry-After.")
                    .font(.system(size: 10))
                    .foregroundStyle(.tertiary)
                Spacer()
                Button("Save") {
                    vm.setRule(AgentRule(name: name, dailyTokenLimit: max(0, daily),
                                         tokensPerMinute: max(0, perMinute)))
                }
                .controlSize(.small)
            }
        }
        .padding(.top, 2)
    }

    private func limitRow(_ label: String, value: Binding<Int>) -> some View {
        HStack {
            Text(label).font(.system(size: 11.5))
            Spacer()
            TextField("0", value: value, format: .number)
                .textFieldStyle(.roundedBorder)
                .controlSize(.small)
                .frame(width: 96)
        }
    }
}

private struct RunawayBanner: View {
    @Environment(AppViewModel.self) var vm
    let alert: AppViewModel.RunawayAlert

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "arrow.triangle.2.circlepath")
                .font(.system(size: 14, weight: .bold))
                .foregroundStyle(Theme.danger)
            VStack(alignment: .leading, spacing: 3) {
                Text(alert.paused ? "Paused \(alert.source): stuck in a loop" : "\(alert.source) looks stuck in a loop")
                    .font(.system(size: 12, weight: .semibold))
                Text("Sent the same request \(alert.repeats) times in 2 minutes · \(Format.relative(alert.date))")
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
            }
            Spacer()
            if vm.isPaused(alert.source) {
                Button("Resume") { vm.resume(alert.source) }.controlSize(.small)
            } else {
                Button("Pause") { vm.pause(alert.source) }.controlSize(.small)
            }
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: Theme.radius, style: .continuous).fill(Theme.danger.opacity(0.12)))
        .overlay(RoundedRectangle(cornerRadius: Theme.radius, style: .continuous)
            .strokeBorder(Theme.danger.opacity(0.35), lineWidth: 1))
    }
}

private struct NamingHint: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            SectionLabel("Name an agent")
            Text("Set the client's API key to ob- followed by a name. Ollama ignores API keys, so nothing else changes. Other keys are never stored.")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            CodeLine("OPENAI_API_KEY=ob-aditya")
            CodeLine("ANTHROPIC_API_KEY=ob-dhruva")
            Text("Or send the header X-OllamaBar-Agent: aditya. Requests that name no agent are grouped by app.")
                .font(.system(size: 10.5))
                .foregroundStyle(.tertiary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .card()
    }
}

private struct CodeLine: View {
    let text: String
    init(_ text: String) { self.text = text }

    var body: some View {
        HStack {
            Text(text)
                .font(.system(size: 11, design: .monospaced))
                .textSelection(.enabled)
            Spacer()
            Button {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(text, forType: .string)
            } label: {
                Image(systemName: "doc.on.doc").font(.system(size: 10.5))
            }
            .buttonStyle(.plain)
            .foregroundStyle(.secondary)
            .help("Copy")
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .background(RoundedRectangle(cornerRadius: 6).fill(Theme.track))
    }
}

#Preview {
    AgentsTab()
        .environment(AppViewModel())
        .frame(width: 380, height: 600)
}
