import AppKit
import OpticianCore

/// Settings kept in UserDefaults.
enum Settings {
    /// Numbers only in the menu bar, for crowded menu bars.
    static let compactTitle = "compactTitle"

    static func placementKey(_ provider: Provider) -> String { provider.rawValue + "Placement" }

    static var selection: ToolSelection {
        ToolSelection { provider in
            let value = UserDefaults.standard.string(forKey: placementKey(provider))
            return value.flatMap(ToolSelection.Placement.init(rawValue:)) ?? .menuBar
        }
    }
}

/// The status item's text, such as "CL 56%  CX 100%  AG 87%  CPU 74%", or
/// "56 100 87 · 74" when compact. Tools not set up are left out. A number turns
/// orange at 75%, or sooner when projected to run out before it resets; red at
/// 90%; and grey when it is stale: its last refresh failed, or it hasn't
/// refreshed in 15 minutes.
enum MenuBarTitle {
    /// Three polls missed.
    static let staleAfter: TimeInterval = 15 * 60

    @MainActor
    static func make(from store: UsageStore, cpu: CPUStore, now: Date, compact: Bool) -> NSAttributedString {
        let title = NSMutableAttributedString()
        let providers = store.menuBarProviders
        for (index, provider) in providers.enumerated() {
            if index > 0 { title.append(NSAttributedString(string: compact ? " " : "  ")) }
            if !compact {
                title.append(NSAttributedString(string: provider.tag + " ", attributes: [
                    .font: NSFont.systemFont(ofSize: 10, weight: .semibold),
                    .foregroundColor: NSColor.secondaryLabelColor,
                ]))
            }
            var (text, color) = value(for: store.states[provider] ?? .init(), now: now)
            if compact { text = text.replacingOccurrences(of: "%", with: "") }
            title.append(NSAttributedString(string: text, attributes: [
                .font: NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .medium),
                .foregroundColor: color,
            ]))
        }
        appendCPU(to: title, reading: cpu.reading, compact: compact, hasPrefix: !providers.isEmpty)
        return title
    }

    private static func appendCPU(to title: NSMutableAttributedString, reading: CPUReading?,
                                  compact: Bool, hasPrefix: Bool) {
        if hasPrefix {
            if compact {
                title.append(NSAttributedString(string: " · ", attributes: [
                    .font: NSFont.systemFont(ofSize: 11, weight: .regular),
                    .foregroundColor: NSColor.secondaryLabelColor,
                ]))
            } else {
                title.append(NSAttributedString(string: "  "))
            }
        }
        if !compact {
            title.append(NSAttributedString(string: "CPU ", attributes: [
                .font: NSFont.systemFont(ofSize: 10, weight: .semibold),
                .foregroundColor: NSColor.secondaryLabelColor,
            ]))
        }
        let (text, textColor): (String, NSColor)
        if let reading {
            let formatted = UsageFormat.percent(reading.totalPercent)
            text = compact ? formatted.replacingOccurrences(of: "%", with: "") : formatted
            textColor = color(for: reading.severity)
        } else {
            text = "…"
            textColor = .secondaryLabelColor
        }
        title.append(NSAttributedString(string: text, attributes: [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .medium),
            .foregroundColor: textColor,
        ]))
    }

    /// Names every number, which the compact title leaves to its order, and
    /// includes CPU load and the agents running.
    @MainActor
    static func tooltip(from store: UsageStore, agents: AgentStore, cpu: CPUStore) -> String {
        let limits = store.menuBarProviders.map { provider in
            let percent = store.states[provider]?.usage?.headlinePercent
            return "\(provider.displayName) \(percent.map(UsageFormat.percent) ?? "–")"
        }
        var extras: [String] = []
        if let reading = cpu.reading {
            let breakdown = reading.roundedBreakdown
            if breakdown.agents > 0 {
                extras.append("CPU \(breakdown.total)% (\(breakdown.agents)% agents)")
            } else {
                extras.append("CPU \(breakdown.total)%")
            }
        }
        if agents.updatedAt != nil, !agents.providers.isEmpty {
            let total = cpu.reading?.totalAgents(providers: agents.providers, known: agents.agents) ?? agents.total
            extras.append("\(total) agent\(total == 1 ? "" : "s") running")
        }
        return (limits + extras).joined(separator: " · ")
    }

    private static func value(for state: UsageStore.State, now: Date) -> (String, NSColor) {
        guard let percent = state.usage?.headlinePercent else {
            let loading = state.usage == nil && state.error == nil
            return (loading ? "…" : "–", .secondaryLabelColor)
        }
        let stale = state.isStale(at: now, maxAge: staleAfter)
        return (UsageFormat.percent(percent), stale ? .tertiaryLabelColor : color(for: state.headlineSeverity ?? .normal))
    }

    private static func color(for severity: Severity) -> NSColor {
        switch severity {
        case .normal: .labelColor
        case .warning: .systemOrange
        case .critical: .systemRed
        }
    }
}
