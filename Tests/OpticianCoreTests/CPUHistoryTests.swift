import Foundation
import Testing
@testable import OpticianCore

struct CPUHistoryTests {
    let start = Date(timeIntervalSince1970: 1_798_000_000)

    /// Records `count` identical readings spaced `step` seconds apart starting at `start`.
    func feed(
        into history: inout CPUHistory,
        reading: CPUReading,
        agents: [Provider: [RunningAgent]] = [:],
        from offset: TimeInterval = 0,
        count: Int,
        step: TimeInterval = 30
    ) -> Date {
        var now = start.addingTimeInterval(offset)
        for i in 0..<count {
            now = start.addingTimeInterval(offset + Double(i) * step)
            history.record(reading, agents: agents, at: now)
        }
        return now
    }

    @Test func staysQuietBeforeMinimumHistoryAccumulates() {
        var history = CPUHistory()
        let hot = CPUReading(totalPercent: 95, agentsPercent: 80, loadAverage: 20, coreCount: 16)
        let now = feed(into: &history, reading: hot, count: 3, step: 15) // 30s span < 60s
        #expect(history.suggestion(at: now) == nil)
    }

    @Test func staysQuietWhenMacHasHeadroom() {
        var history = CPUHistory()
        let calm = CPUReading(
            totalPercent: 28, agentsPercent: 10, loadAverage: 4.0, coreCount: 16,
            topOther: [CPUConsumer(name: "Google Chrome", percent: 12)]
        )
        let now = feed(into: &history, reading: calm, count: 21, step: 30) // 10m
        #expect(history.suggestion(at: now) == nil)
    }

    @Test func doesNotTreatHighIOLoadAtLowCPUAsSaturation() {
        var history = CPUHistory()
        let ioWait = CPUReading(
            totalPercent: 30, agentsPercent: 10, loadAverage: 19.0, coreCount: 16,
            topOther: [CPUConsumer(name: "Google Chrome", percent: 12)]
        )
        let now = feed(into: &history, reading: ioWait, count: 21, step: 30)
        #expect(history.suggestion(at: now) == nil)
    }

    @Test func suggestsPausingSingleDominantAgentOverTenMinutes() {
        var history = CPUHistory()
        let codex = RunningAgent(id: "x1", title: "Grill me on the handoff doc")
        let reading = CPUReading(
            totalPercent: 80, agentsPercent: 54, loadAverage: 14.0, coreCount: 16,
            byProvider: [.codex: 42, .claude: 12],
            byAgent: ["x1": 42],
            topOther: [CPUConsumer(name: "Google Chrome", percent: 14)]
        )
        let now = feed(into: &history, reading: reading, agents: [.codex: [codex]], count: 21, step: 30)
        #expect(history.suggestion(at: now)?.text == "Pause Codex “Grill me on the handoff…” — 42% avg over 10m")
    }

    @Test func doesNotSuggestPausingAnAgentThatAlreadyExited() {
        var history = CPUHistory()
        let dead = RunningAgent(id: "x1", title: "Old build")
        let hot = CPUReading(
            totalPercent: 85, agentsPercent: 60, loadAverage: 16.0, coreCount: 16,
            byProvider: [.codex: 60], byAgent: ["x1": 60]
        )
        _ = feed(into: &history, reading: hot, agents: [.codex: [dead]], from: 0, count: 16, step: 30)
        // For the last 2 minutes `dead` is gone, replaced by Google Chrome using 40%.
        let chromeNow = CPUReading(
            totalPercent: 65, agentsPercent: 5, loadAverage: 12.0, coreCount: 16,
            topOther: [CPUConsumer(name: "Google Chrome", percent: 45)]
        )
        let now = feed(into: &history, reading: chromeNow, agents: [:], from: 480, count: 5, step: 30)
        let text = history.suggestion(at: now)?.text ?? ""
        #expect(!text.contains("Old build"))
    }

    @Test func suggestsClosingHeavyBrowserTabsWhenBrowserDominates() {
        var history = CPUHistory()
        let reading = CPUReading(
            totalPercent: 72, agentsPercent: 14, loadAverage: 12.0, coreCount: 16,
            byProvider: [.antigravity: 14],
            topOther: [
                CPUConsumer(name: "Google Chrome", percent: 38),
                CPUConsumer(name: "macOS", percent: 12),
            ]
        )
        let now = feed(into: &history, reading: reading, count: 21, step: 30)
        #expect(history.suggestion(at: now)?.text == "Close heavy Google Chrome tabs — 38% avg over 10m")
    }

    @Test func suggestsCheckingStrayNodeProcessesWhenDevRuntimeDominates() {
        var history = CPUHistory()
        let reading = CPUReading(
            totalPercent: 68, agentsPercent: 10, loadAverage: 11.0, coreCount: 16,
            topOther: [CPUConsumer(name: "node", percent: 34)]
        )
        let now = feed(into: &history, reading: reading, count: 21, step: 30)
        #expect(history.suggestion(at: now)?.text == "Check stray node processes — 34% avg over 10m")
    }

    @Test func suggestsQuittingNonBrowserAppWhenItDominates() {
        var history = CPUHistory()
        let reading = CPUReading(
            totalPercent: 78, agentsPercent: 12, loadAverage: 13.0, coreCount: 16,
            topOther: [CPUConsumer(name: "LM Studio", percent: 48)]
        )
        let now = feed(into: &history, reading: reading, count: 21, step: 30)
        #expect(history.suggestion(at: now)?.text == "Quit or pause LM Studio — 48% avg over 10m")
    }

    @Test func suggestsPausingMultipleAgentsWhenLoadIsSpreadAcrossTools() {
        var history = CPUHistory()
        let c1 = RunningAgent(id: "c1", title: "Alpha", pid: 10)
        let c2 = RunningAgent(id: "c2", title: "Beta", pid: 11)
        let a1 = RunningAgent(id: "a1", title: "Gamma", pid: 20)
        let a2 = RunningAgent(id: "a2", title: "Delta", pid: 21)
        let reading = CPUReading(
            totalPercent: 76, agentsPercent: 60, loadAverage: 14.0, coreCount: 16,
            byProvider: [.claude: 30, .antigravity: 30],
            byAgent: ["c1": 15, "c2": 15, "a1": 15, "a2": 15]
        )
        let now = feed(into: &history, reading: reading,
                       agents: [.claude: [c1, c2], .antigravity: [a1, a2]], count: 21, step: 30)
        #expect(history.suggestion(at: now)?.text == "Pause 1–2 agents — agents averaged 60% over 10m")
    }

    @Test func suggestsFewerAgentsForOneProviderWhenSpreadAcrossItsSessions() {
        var history = CPUHistory()
        let x1 = RunningAgent(id: "x1", title: "One")
        let x2 = RunningAgent(id: "x2", title: "Two")
        let x3 = RunningAgent(id: "x3", title: "Three")
        let reading = CPUReading(
            totalPercent: 72, agentsPercent: 54, loadAverage: 13.0, coreCount: 16,
            byProvider: [.codex: 45, .claude: 9],
            byAgent: ["x1": 15, "x2": 15, "x3": 15]
        )
        let now = feed(into: &history, reading: reading, agents: [.codex: [x1, x2, x3]], count: 21, step: 30)
        #expect(history.suggestion(at: now)?.text == "Run fewer Codex agents at once — 45% avg over 10m")
    }

    @Test func suggestsActivityMonitorWhenMacOSBackgroundWorkDominates() {
        var history = CPUHistory()
        let reading = CPUReading(
            totalPercent: 64, agentsPercent: 6, loadAverage: 11.0, coreCount: 16,
            topOther: [CPUConsumer(name: "macOS", percent: 44)]
        )
        let now = feed(into: &history, reading: reading, count: 21, step: 30)
        #expect(history.suggestion(at: now)?.text == "macOS background work averaged 44% over 10m — check Activity Monitor")
    }

    @Test func clearsSuggestionOnceTheMacHasCooledDown() {
        var history = CPUHistory()
        let hot = CPUReading(
            totalPercent: 90, agentsPercent: 70, loadAverage: 18.0, coreCount: 16,
            topOther: [CPUConsumer(name: "Google Chrome", percent: 15)]
        )
        _ = feed(into: &history, reading: hot, from: 0, count: 15, step: 30)
        let cool = CPUReading(totalPercent: 18, agentsPercent: 4, loadAverage: 3.0, coreCount: 16)
        let now = feed(into: &history, reading: cool, from: 450, count: 5, step: 30)
        #expect(history.suggestion(at: now) == nil)
    }

    @Test func triggersOnFrequentSaturationBurstsAndReportsActualSpan() {
        var history = CPUHistory()
        let burst = CPUReading(
            totalPercent: 88, agentsPercent: 10, loadAverage: 18.0, coreCount: 16,
            topOther: [CPUConsumer(name: "Google Chrome", percent: 50)]
        )
        let moderate = CPUReading(
            totalPercent: 40, agentsPercent: 10, loadAverage: 13.0, coreCount: 16,
            topOther: [CPUConsumer(name: "Google Chrome", percent: 20)]
        )
        // 3 minutes total: 2 bursts + 5 moderate readings -> avg ~54% (<55%), but 2/7 = 28% saturated!
        var now = start
        for i in 0..<7 {
            now = start.addingTimeInterval(Double(i) * 30)
            history.record(i == 1 || i == 5 ? burst : moderate, agents: [:], at: now)
        }
        let suggestion = history.suggestion(at: now)?.text ?? ""
        #expect(suggestion.contains("Google Chrome"))
        #expect(suggestion.contains("over 3m"))
    }
}
