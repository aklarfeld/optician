import Foundation

/// A plain-English suggestion for freeing up CPU, derived from the last 10 minutes of load.
public struct CPUSuggestion: Equatable, Sendable {
    public var text: String

    public init(text: String) {
        self.text = text
    }
}

/// Rolling 10-minute history of Mac CPU load, used to suggest the single most
/// effective thing to pause or close when the computer has been bogged down.
public struct CPUHistory: Sendable {
    /// How far back load is averaged.
    public static let lookback: TimeInterval = 10 * 60
    /// Wait for at least this much history before giving advice, so brief launch bursts don't mislead.
    public static let minimumSpan: TimeInterval = 60
    /// Recent window used to confirm the Mac hasn't already cooled down.
    static let recentSpan: TimeInterval = 60

    /// Sustained average CPU% that warrants a suggestion.
    static let sustainedAverage: Double = 55
    /// Fraction of samples at >= 80% CPU or load >= cores that warrants a suggestion.
    static let saturatedFraction: Double = 0.25
    /// Recent-minute average CPU% below which (with low load) the Mac is considered cooled down.
    static let cooledDownAverage: Double = 35

    private static let browsers: Set<String> = [
        "Google Chrome", "Firefox", "Safari", "Arc", "Brave Browser", "Microsoft Edge", "Chromium", "Zen",
    ]
    private static let devRuntimes: Set<String> = [
        "node", "esbuild", "swift", "swiftc", "python", "python3", "cargo", "rustc",
        "java", "go", "ruby", "bun", "deno", "vite", "webpack", "tsc",
    ]

    private struct AgentPoint: Sendable {
        let id: String
        let title: String
        let provider: Provider
        let percent: Double
    }

    private struct Entry: Sendable {
        let date: Date
        let totalPercent: Double
        let agentsPercent: Double
        let otherPercent: Double
        let loadAverage: Double
        let coreCount: Int
        let byProvider: [Provider: Double]
        let agents: [AgentPoint]
        let other: [String: Double]

        var isSaturated: Bool {
            totalPercent >= 80 || (totalPercent >= 75 && loadAverage >= Double(max(1, coreCount)))
        }
    }

    private var entries: [Entry] = []

    public init() {}

    public mutating func reset() {
        entries.removeAll()
    }

    public mutating func record(
        _ reading: CPUReading,
        agents knownAgents: [Provider: [RunningAgent]],
        at date: Date
    ) {
        var agentPoints: [AgentPoint] = []
        for provider in Provider.allCases {
            let merged = reading.mergedAgents(for: provider, known: knownAgents[provider] ?? [])
            for agent in merged {
                agentPoints.append(AgentPoint(
                    id: agent.id,
                    title: agent.title,
                    provider: provider,
                    percent: reading.percent(for: agent)
                ))
            }
        }
        let other = Dictionary(reading.topOther.map { ($0.name, $0.percent) }, uniquingKeysWith: +)
        entries.append(Entry(
            date: date,
            totalPercent: reading.totalPercent,
            agentsPercent: reading.agentsPercent,
            otherPercent: reading.otherPercent,
            loadAverage: reading.loadAverage,
            coreCount: reading.coreCount,
            byProvider: reading.byProvider,
            agents: agentPoints,
            other: other
        ))
        entries = entries.filter { date.timeIntervalSince($0.date) <= Self.lookback }
    }

    /// Returns one actionable suggestion if the Mac has been under sustained CPU pressure
    /// and hasn't already cooled down; returns `nil` when there is plenty of headroom.
    public func suggestion(at now: Date) -> CPUSuggestion? {
        let window = entries.filter { now.timeIntervalSince($0.date) <= Self.lookback }
        guard window.count >= 2, let first = window.first, let latest = window.last else { return nil }
        let span = latest.date.timeIntervalSince(first.date)
        guard span >= Self.minimumSpan else { return nil }

        let count = Double(window.count)
        let avgTotal = window.reduce(0.0) { $0 + $1.totalPercent } / count
        let avgAgents = window.reduce(0.0) { $0 + $1.agentsPercent } / count
        let avgOther = window.reduce(0.0) { $0 + $1.otherPercent } / count
        let satFraction = Double(window.filter(\.isSaturated).count) / count

        guard avgTotal >= Self.sustainedAverage || satFraction >= Self.saturatedFraction else { return nil }

        // Don't nag if the Mac has already cooled down over the last minute.
        let recent = window.filter { latest.date.timeIntervalSince($0.date) <= Self.recentSpan }
        let recentAvg = recent.reduce(0.0) { $0 + $1.totalPercent } / Double(max(1, recent.count))
        let stillContended = latest.totalPercent >= 50 && latest.loadAverage >= Double(max(1, latest.coreCount))
        guard recentAvg >= Self.cooledDownAverage || stillContended else { return nil }

        let spanText = Self.spanLabel(span)

        // Average per running agent (only agents still present in the latest sample).
        let liveAgentIDs = Set(latest.agents.map(\.id))
        var agentSums: [String: (title: String, provider: Provider, sum: Double)] = [:]
        for entry in window {
            for point in entry.agents where liveAgentIDs.contains(point.id) {
                var current = agentSums[point.id] ?? (point.title, point.provider, 0)
                current.title = point.title
                current.sum += point.percent
                agentSums[point.id] = current
            }
        }
        let topAgent = agentSums.values
            .map { (title: $0.title, provider: $0.provider, avg: $0.sum / count) }
            .max { $0.avg < $1.avg }

        // Average per provider.
        var providerSums: [Provider: Double] = [:]
        for entry in window {
            for (provider, pct) in entry.byProvider {
                providerSums[provider, default: 0] += pct
            }
        }
        let topProvider = providerSums
            .map { (provider: $0.key, avg: $0.value / count) }
            .max { $0.avg < $1.avg }

        // Average per non-agent consumer (only apps still seen in the last minute).
        let recentOtherNames = Set(recent.flatMap { $0.other.keys })
        var otherSums: [String: Double] = [:]
        for entry in window {
            for (name, pct) in entry.other {
                otherSums[name, default: 0] += pct
            }
        }
        let macOSAvg = (otherSums["macOS"] ?? 0) / count
        let topApp = otherSums
            .filter { $0.key != "macOS" && recentOtherNames.contains($0.key) }
            .map { (name: $0.key, avg: $0.value / count) }
            .max { $0.avg < $1.avg }

        // 1. One specific running agent is dominating CPU.
        if let agent = topAgent,
           agent.avg >= 20,
           agent.avg >= (topApp?.avg ?? 0),
           agent.avg >= avgAgents * 0.45 || agent.avg >= 30 {
            let pct = Int(agent.avg.rounded())
            return CPUSuggestion(text: "Pause \(agent.provider.displayName) “\(Self.shortTitle(agent.title))” — \(pct)% avg over \(spanText)")
        }

        // 2. One specific non-agent app or process is dominating CPU.
        if let app = topApp,
           app.avg >= 15,
           app.avg >= avgAgents * 0.6 || (avgOther > avgAgents && app.avg >= 12) {
            return CPUSuggestion(text: Self.appAdvice(app.name, avg: app.avg, span: spanText))
        }

        // 3. Multiple agents together are the primary load.
        if avgAgents >= 25, avgAgents >= avgOther {
            if let provider = topProvider, provider.avg >= 25, provider.avg >= avgAgents * 0.65 {
                let pct = Int(provider.avg.rounded())
                return CPUSuggestion(text: "Run fewer \(provider.provider.displayName) agents at once — \(pct)% avg over \(spanText)")
            }
            let pct = Int(avgAgents.rounded())
            return CPUSuggestion(text: "Pause 1–2 agents — agents averaged \(pct)% over \(spanText)")
        }

        // 4. A non-agent app with noticeable sustained usage.
        if let app = topApp, app.avg >= 8, app.avg >= macOSAvg {
            return CPUSuggestion(text: Self.appAdvice(app.name, avg: app.avg, span: spanText))
        }

        // 5. Uninspected macOS system activity dominates.
        if macOSAvg >= 20 {
            let pct = Int(macOSAvg.rounded())
            return CPUSuggestion(text: "macOS background work averaged \(pct)% over \(spanText) — check Activity Monitor")
        }

        // 6. Broad combined load.
        let totalPct = Int(avgTotal.rounded())
        if avgAgents >= 15 {
            return CPUSuggestion(text: "Pause 1–2 agents — CPU averaged \(totalPct)% over \(spanText)")
        }
        return CPUSuggestion(text: "Close background apps — CPU averaged \(totalPct)% over \(spanText)")
    }

    private static func appAdvice(_ name: String, avg: Double, span: String) -> String {
        let pct = Int(avg.rounded())
        if browsers.contains(name) {
            return "Close heavy \(name) tabs — \(pct)% avg over \(span)"
        }
        if devRuntimes.contains(name) {
            return "Check stray \(name) processes — \(pct)% avg over \(span)"
        }
        return "Quit or pause \(name) — \(pct)% avg over \(span)"
    }

    private static func shortTitle(_ title: String) -> String {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count > 26 else { return trimmed }
        let prefix = String(trimmed.prefix(25))
        if let space = prefix.lastIndex(of: " "), prefix.distance(from: prefix.startIndex, to: space) >= 12 {
            return String(prefix[..<space]) + "…"
        }
        return prefix.trimmingCharacters(in: .whitespaces) + "…"
    }

    private static func spanLabel(_ seconds: TimeInterval) -> String {
        let minutes = max(1, min(10, Int((seconds / 60).rounded())))
        return "\(minutes)m"
    }
}
