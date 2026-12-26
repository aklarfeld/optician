import Foundation
import Testing
@testable import OpticianCore

private let sec: UInt64 = 1_000_000_000

/// Convenience factory for synthetic `SystemSample` fixtures (16 cores, 2s window by default).
private func sample(
    at seconds: UInt64,
    busy: UInt64 = 0,
    total: UInt64 = 100,
    load: Double = 2.0,
    cores: Int = 16,
    processes: [ProcessSample] = []
) -> SystemSample {
    SystemSample(
        timestampNs: seconds * sec,
        hostTicks: HostCPUTicks(busy: busy, total: total),
        loadAverage: load,
        coreCount: cores,
        processes: processes
    )
}

struct CPUAttributionTests {
    @Test func computesSystemTotalFromHostCPUTicks() {
        let prev = sample(at: 10, busy: 100, total: 1_000)
        let curr = sample(at: 12, busy: 184, total: 1_100, load: 13.4, cores: 16)
        let reading = CPUAttribution.compute(previous: prev, current: curr, agents: [:], ownPID: 999)
        #expect(reading.totalPercent == 84)
        #expect(reading.agentsPercent == 0)
        #expect(reading.otherPercent == 84)
        #expect(reading.loadAverage == 13.4)
        #expect(reading.coreCount == 16)
        #expect(reading.severity == .warning)
    }

    @Test func disabledToolIsOtherCPUWithOrWithoutAKnownAgent() {
        let prev = sample(at: 10, cores: 1)
        let curr = sample(at: 12, busy: 50, total: 200, cores: 1, processes: [
            ProcessSample(pid: 10, parent: 1, startTimeNs: 11 * sec, selfTimeNs: sec, name: "agy"),
        ])
        for known in [[], [RunningAgent(id: "worker", title: "task", pid: 10)]] {
            let reading = CPUAttribution.compute(previous: prev, current: curr, agents: [.antigravity: known],
                                                 ownPID: 999, tracked: [.codex])
            #expect(reading.totalPercent == 50)
            #expect(reading.agentsPercent == 0)
            #expect(reading.unlistedAgents.isEmpty)
            #expect(reading.topOther.first?.name == "agy")
        }
    }

    @Test func handlesZeroElapsedTimeAndTicksSafely() {
        let s = sample(at: 10, busy: 100, total: 1_000)
        let reading = CPUAttribution.compute(previous: s, current: s, agents: [:], ownPID: 999)
        #expect(reading.totalPercent == 0)
        #expect(reading.agentsPercent == 0)
    }

    @Test func attributesDirectAgentAndDescendantSubtree() {
        // 4 cores, 2s window => 8s total Mac CPU capacity.
        // Claude (pid 10) uses 0.4s self + child node (pid 11) uses 1.6s = 2.0s / 8.0s = 25% of Mac.
        let claude = RunningAgent(id: "s-1", title: "Refactor", status: "busy", pid: 10, cwd: "/Code/app")
        let prev = sample(at: 10, busy: 0, total: 100, cores: 4, processes: [
            ProcessSample(pid: 10, parent: 1, startTimeNs: 1 * sec, selfTimeNs: 5 * sec, name: "claude"),
            ProcessSample(pid: 11, parent: 10, startTimeNs: 2 * sec, selfTimeNs: 1 * sec, name: "node"),
        ])
        let curr = sample(at: 12, busy: 50, total: 200, cores: 4, processes: [
            ProcessSample(pid: 10, parent: 1, startTimeNs: 1 * sec, selfTimeNs: 5_400_000_000, name: "claude"),
            ProcessSample(pid: 11, parent: 10, startTimeNs: 2 * sec, selfTimeNs: 2_600_000_000, name: "node"),
        ])
        let reading = CPUAttribution.compute(previous: prev, current: curr, agents: [.claude: [claude]], ownPID: 999)
        #expect(abs(reading.totalPercent - 50) < 0.01)
        #expect(abs((reading.byAgent["s-1"] ?? 0) - 25) < 0.01)
        #expect(abs((reading.byProvider[.claude] ?? 0) - 25) < 0.01)
        #expect(abs(reading.agentsPercent - 25) < 0.01)
        #expect(abs(reading.otherPercent - 25) < 0.01)
    }

    @Test func preservesShortLivedReapedChildrenWithoutFakeSpikes() {
        // 4 cores, 2s window => 8s capacity.
        // Child pid 11 already had 10s CPU before t=10, burned 2s more during [10, 12], then exited
        // and was reaped by pid 10 (adding 12s to pid 10's childTimeNs). True delta must be 2s (25%), not 12s!
        let claude = RunningAgent(id: "s-1", title: "Tests", pid: 10)
        let prev = sample(at: 10, busy: 0, total: 100, cores: 4, processes: [
            ProcessSample(pid: 10, parent: 1, startTimeNs: 1 * sec, selfTimeNs: 1 * sec, childTimeNs: 0, name: "claude"),
            ProcessSample(pid: 11, parent: 10, startTimeNs: 2 * sec, selfTimeNs: 10 * sec, childTimeNs: 0, name: "node"),
        ])
        let curr = sample(at: 12, busy: 40, total: 200, cores: 4, processes: [
            ProcessSample(pid: 10, parent: 1, startTimeNs: 1 * sec, selfTimeNs: 1 * sec, childTimeNs: 12 * sec, name: "claude"),
        ])
        let reading = CPUAttribution.compute(previous: prev, current: curr, agents: [.claude: [claude]], ownPID: 999)
        #expect(abs((reading.byAgent["s-1"] ?? 0) - 25) < 0.01)
    }

    @Test func ignoresReparentedLiveChildLeavingSubtree() {
        // Detached daemon pid 11 moved from parent 10 to parent 1 while alive.
        // Its old 10s CPU shouldn't cancel out pid 10's 2s of new work.
        let claude = RunningAgent(id: "s-1", title: "Server", pid: 10)
        let prev = sample(at: 10, busy: 0, total: 100, cores: 4, processes: [
            ProcessSample(pid: 10, parent: 1, startTimeNs: 1 * sec, selfTimeNs: 1 * sec, name: "claude"),
            ProcessSample(pid: 11, parent: 10, startTimeNs: 2 * sec, selfTimeNs: 10 * sec, name: "node"),
        ])
        let curr = sample(at: 12, busy: 40, total: 200, cores: 4, processes: [
            ProcessSample(pid: 10, parent: 1, startTimeNs: 1 * sec, selfTimeNs: 3 * sec, name: "claude"),
            ProcessSample(pid: 11, parent: 1, startTimeNs: 2 * sec, selfTimeNs: 10 * sec, name: "node"),
        ])
        let reading = CPUAttribution.compute(previous: prev, current: curr, agents: [.claude: [claude]], ownPID: 999)
        #expect(abs((reading.byAgent["s-1"] ?? 0) - 25) < 0.01)
    }

    @Test func doesNotSpikeWhenNestedListedAgentExitsAndIsReaped() {
        // Known agent pid 20 was a child of known agent pid 10, had 50s lifetime CPU, then exited
        // and got reaped into pid 10's childTimeNs. Pid 10 itself did 0s of work in [10, 12].
        let parent = RunningAgent(id: "p", title: "Parent", pid: 10)
        let child = RunningAgent(id: "c", title: "Child", pid: 20)
        let prev = sample(at: 10, busy: 0, total: 100, cores: 4, processes: [
            ProcessSample(pid: 10, parent: 1, startTimeNs: 1 * sec, selfTimeNs: 1 * sec, childTimeNs: 0, name: "claude"),
            ProcessSample(pid: 20, parent: 10, startTimeNs: 2 * sec, selfTimeNs: 50 * sec, childTimeNs: 0, name: "claude"),
        ])
        let curr = sample(at: 12, busy: 10, total: 200, cores: 4, processes: [
            ProcessSample(pid: 10, parent: 1, startTimeNs: 1 * sec, selfTimeNs: 1 * sec, childTimeNs: 50 * sec, name: "claude"),
        ])
        let reading = CPUAttribution.compute(previous: prev, current: curr, agents: [.claude: [parent]], ownPID: 999)
        // Even if `child` was listed at prev and disappeared by curr, test with both listed:
        let bothListed = CPUAttribution.compute(previous: prev, current: curr, agents: [.claude: [parent, child]], ownPID: 999)
        // When `child` is gone in curr, `parent` shouldn't show a 50s spike when `child` wasn't excluded in prev.
        // And when `child` WAS in `known` at curr's call (e.g. before AgentStore refreshes), `allRoots` didn't
        // contain pid 20 (since pid 20 isn't in currByPID), so prevTree ALREADY included pid 20 -> delta is 0!
        #expect(reading.byAgent["p"] == 0)
        #expect(bothListed.byAgent["p"] == 0)
    }

    @Test func excludesOpticiansOwnSubtreeFromAgents() {
        // Optician (pid 500) spawns `claude -p /usage` (pid 501) and `codex app-server` (pid 502).
        let prev = sample(at: 10, busy: 0, total: 100, cores: 4, processes: [
            ProcessSample(pid: 500, parent: 1, startTimeNs: 1 * sec, selfTimeNs: 0, name: "Optician"),
            ProcessSample(pid: 501, parent: 500, startTimeNs: 9 * sec, selfTimeNs: 0, name: "claude"),
            ProcessSample(pid: 502, parent: 500, startTimeNs: 9 * sec, selfTimeNs: 0, name: "codex"),
        ])
        let curr = sample(at: 12, busy: 50, total: 200, cores: 4, processes: [
            ProcessSample(pid: 500, parent: 1, startTimeNs: 1 * sec, selfTimeNs: 0, name: "Optician"),
            ProcessSample(pid: 501, parent: 500, startTimeNs: 9 * sec, selfTimeNs: 2 * sec, name: "claude"),
            ProcessSample(pid: 502, parent: 500, startTimeNs: 9 * sec, selfTimeNs: 2 * sec, name: "codex"),
        ])
        let reading = CPUAttribution.compute(previous: prev, current: curr, agents: [:], ownPID: 500)
        #expect(reading.agentsPercent == 0)
        #expect(reading.byProvider.isEmpty)
        #expect(reading.unlistedAgents.isEmpty)
    }

    @Test func creditsNestedCodexExecToLaunchingAntigravityAgent() {
        // `agy` (pid 30) launches `codex exec` (pid 31) for a code review.
        // CPU belongs to `agy`, NOT double-counted under Codex.
        let agy = RunningAgent(id: "30", title: "voice-ux", pid: 30, cwd: "/Code/voice-ux")
        let prev = sample(at: 10, busy: 0, total: 100, cores: 4, processes: [
            ProcessSample(pid: 30, parent: 1, startTimeNs: 1 * sec, selfTimeNs: 1 * sec, name: "agy"),
            ProcessSample(pid: 31, parent: 30, startTimeNs: 5 * sec, selfTimeNs: 0, name: "codex"),
        ])
        let curr = sample(at: 12, busy: 50, total: 200, cores: 4, processes: [
            ProcessSample(pid: 30, parent: 1, startTimeNs: 1 * sec, selfTimeNs: 1 * sec, name: "agy"),
            ProcessSample(pid: 31, parent: 30, startTimeNs: 5 * sec, selfTimeNs: 2 * sec, name: "codex"),
        ])
        let reading = CPUAttribution.compute(previous: prev, current: curr, agents: [.antigravity: [agy]], ownPID: 999)
        #expect(abs((reading.byAgent["30"] ?? 0) - 25) < 0.01)
        #expect(abs((reading.byProvider[.antigravity] ?? 0) - 25) < 0.01)
        #expect(reading.byProvider[.codex] == nil)
        #expect(reading.unlistedAgents.isEmpty)
    }

    @Test func attributesSingleCodexThreadAcrossNestedDaemonAndChildren() {
        // codex (40) -> codex daemon (41) -> zsh (42) -> esbuild (43) burning 4s in a 2s 4-core window (50%).
        let thread = RunningAgent(id: "t-1", title: "Grill me", cwd: "/Code/app")
        let prev = sample(at: 10, busy: 0, total: 100, cores: 4, processes: [
            ProcessSample(pid: 40, parent: 1, startTimeNs: 1 * sec, name: "codex", cwd: "/Code/app"),
            ProcessSample(pid: 41, parent: 40, startTimeNs: 1 * sec, name: "codex", cwd: "/Code/app"),
            ProcessSample(pid: 42, parent: 41, startTimeNs: 5 * sec, name: "zsh", cwd: "/Code/app/sub"),
            ProcessSample(pid: 43, parent: 42, startTimeNs: 5 * sec, selfTimeNs: 1 * sec, name: "esbuild"),
        ])
        let curr = sample(at: 12, busy: 60, total: 200, cores: 4, processes: [
            ProcessSample(pid: 40, parent: 1, startTimeNs: 1 * sec, name: "codex", cwd: "/Code/app"),
            ProcessSample(pid: 41, parent: 40, startTimeNs: 1 * sec, name: "codex", cwd: "/Code/app"),
            ProcessSample(pid: 42, parent: 41, startTimeNs: 5 * sec, name: "zsh", cwd: "/Code/app/sub"),
            ProcessSample(pid: 43, parent: 42, startTimeNs: 5 * sec, selfTimeNs: 5 * sec, name: "esbuild"),
        ])
        let reading = CPUAttribution.compute(previous: prev, current: curr, agents: [.codex: [thread]], ownPID: 999)
        #expect(abs((reading.byProvider[.codex] ?? 0) - 50) < 0.01)
        #expect(abs((reading.byAgent["t-1"] ?? 0) - 50) < 0.01)
    }

    @Test func matchesMultipleCodexThreadsByCommandChildCWD() {
        // Shared Codex daemon (40 -> 41) spawns two shells in different project folders.
        let t1 = RunningAgent(id: "t-1", title: "Worktree A", cwd: "/Code/repo-a")
        let t2 = RunningAgent(id: "t-2", title: "Worktree B", cwd: "/Code/repo-b")
        let prev = sample(at: 10, busy: 0, total: 100, cores: 4, processes: [
            ProcessSample(pid: 40, parent: 1, startTimeNs: 1 * sec, name: "codex", cwd: "/Code"),
            ProcessSample(pid: 41, parent: 40, startTimeNs: 1 * sec, name: "codex", cwd: "/Code"),
            ProcessSample(pid: 42, parent: 41, startTimeNs: 2 * sec, name: "zsh", cwd: "/Code/repo-a/tests"),
            ProcessSample(pid: 43, parent: 42, startTimeNs: 2 * sec, selfTimeNs: 0, name: "node"),
            ProcessSample(pid: 44, parent: 41, startTimeNs: 2 * sec, name: "zsh", cwd: "/Code/repo-b"),
            ProcessSample(pid: 45, parent: 44, startTimeNs: 2 * sec, selfTimeNs: 0, name: "swiftc"),
        ])
        let curr = sample(at: 12, busy: 80, total: 200, cores: 4, processes: [
            ProcessSample(pid: 40, parent: 1, startTimeNs: 1 * sec, name: "codex", cwd: "/Code"),
            ProcessSample(pid: 41, parent: 40, startTimeNs: 1 * sec, name: "codex", cwd: "/Code"),
            ProcessSample(pid: 42, parent: 41, startTimeNs: 2 * sec, name: "zsh", cwd: "/Code/repo-a/tests"),
            ProcessSample(pid: 43, parent: 42, startTimeNs: 2 * sec, selfTimeNs: 4 * sec, name: "node"),
            ProcessSample(pid: 44, parent: 41, startTimeNs: 2 * sec, name: "zsh", cwd: "/Code/repo-b"),
            ProcessSample(pid: 45, parent: 44, startTimeNs: 2 * sec, selfTimeNs: 2 * sec, name: "swiftc"),
        ])
        let reading = CPUAttribution.compute(previous: prev, current: curr, agents: [.codex: [t1, t2]], ownPID: 999)
        #expect(abs((reading.byAgent["t-1"] ?? 0) - 50) < 0.01)
        #expect(abs((reading.byAgent["t-2"] ?? 0) - 25) < 0.01)
        #expect(abs((reading.byProvider[.codex] ?? 0) - 75) < 0.01)
    }

    @Test func doesNotGuessWhenTwoCodexThreadsShareTheSameCWD() {
        let t1 = RunningAgent(id: "t-1", title: "First", cwd: "/Code/app")
        let t2 = RunningAgent(id: "t-2", title: "Second", cwd: "/Code/app")
        let prev = sample(at: 10, busy: 0, total: 100, cores: 4, processes: [
            ProcessSample(pid: 40, parent: 1, startTimeNs: 1 * sec, selfTimeNs: 0, name: "codex", cwd: "/Code/app"),
        ])
        let curr = sample(at: 12, busy: 50, total: 200, cores: 4, processes: [
            ProcessSample(pid: 40, parent: 1, startTimeNs: 1 * sec, selfTimeNs: 2 * sec, name: "codex", cwd: "/Code/app"),
        ])
        let reading = CPUAttribution.compute(previous: prev, current: curr, agents: [.codex: [t1, t2]], ownPID: 999)
        #expect(abs((reading.byProvider[.codex] ?? 0) - 25) < 0.01)
        #expect(reading.byAgent["t-1"] == nil)
        #expect(reading.byAgent["t-2"] == nil)
    }

    @Test func surfacesBusyUnlistedCodexAndIgnoresIdleBrokers() {
        // No Codex threads in `AgentStore`: pid 40 is burning 25% compiling in `app-feature`;
        // pid 50 is an idle codex app-server broker at 0%.
        let prev = sample(at: 10, busy: 0, total: 100, cores: 4, processes: [
            ProcessSample(pid: 40, parent: 1, startTimeNs: 1 * sec, name: "codex", cwd: "/Code/app"),
            ProcessSample(pid: 41, parent: 40, startTimeNs: 5 * sec, selfTimeNs: 0, name: "zsh", cwd: "/Code/app-feature"),
            ProcessSample(pid: 50, parent: 1, startTimeNs: 1 * sec, name: "codex", cwd: "/Code/idle-broker"),
        ])
        let curr = sample(at: 12, busy: 40, total: 200, cores: 4, processes: [
            ProcessSample(pid: 40, parent: 1, startTimeNs: 1 * sec, name: "codex", cwd: "/Code/app"),
            ProcessSample(pid: 41, parent: 40, startTimeNs: 5 * sec, selfTimeNs: 2 * sec, name: "zsh", cwd: "/Code/app-feature"),
            ProcessSample(pid: 50, parent: 1, startTimeNs: 1 * sec, name: "codex", cwd: "/Code/idle-broker"),
        ])
        let reading = CPUAttribution.compute(previous: prev, current: curr, agents: [:], ownPID: 999)
        let unlisted = reading.unlistedAgents[.codex] ?? []
        #expect(unlisted.count == 1)
        #expect(unlisted.first?.title == "app-feature")
        #expect(abs((reading.percent(for: unlisted[0])) - 25) < 0.01)
    }

    @Test func handlesPIDReuseWithoutUnderflow() {
        // Old pid 10 had 100s CPU; a new process reused pid 10 at t=11 and used 2s.
        let agent = RunningAgent(id: "10", title: "worker", pid: 10)
        let prev = sample(at: 10, busy: 0, total: 100, cores: 4, processes: [
            ProcessSample(pid: 10, parent: 1, startTimeNs: 1 * sec, selfTimeNs: 100 * sec, name: "agy"),
        ])
        let curr = sample(at: 12, busy: 40, total: 200, cores: 4, processes: [
            ProcessSample(pid: 10, parent: 1, startTimeNs: 11 * sec, selfTimeNs: 2 * sec, name: "agy"),
        ])
        let reading = CPUAttribution.compute(previous: prev, current: curr, agents: [.antigravity: [agent]], ownPID: 999)
        #expect(abs((reading.byAgent["10"] ?? 0) - 25) < 0.01)
    }

    @Test func roundedBreakdownAlwaysSumsToTotal() {
        let reading = CPUReading(totalPercent: 83.6, agentsPercent: 57.6, loadAverage: 12, coreCount: 16)
        let b = reading.roundedBreakdown
        #expect(b.total == 84)
        #expect(b.agents == 58)
        #expect(b.other == 26)
        #expect(b.agents + b.other == b.total)

        // Even if agentsPercent slightly overshoots totalPercent due to sampling skew, clamp cleanly.
        let skewed = CPUReading(totalPercent: 50.2, agentsPercent: 51.4, loadAverage: 8, coreCount: 16)
        let sb = skewed.roundedBreakdown
        #expect(sb.total == 50)
        #expect(sb.agents == 50)
        #expect(sb.other == 0)
    }

    @Test func mergedAgentsSortsBusiestFirstAndDeduplicatesByPID() {
        let idle = RunningAgent(id: "a1", title: "idle-worker", pid: 10)
        let busy = RunningAgent(id: "a2", title: "busy-worker", pid: 20)
        let duplicate = RunningAgent(id: "antigravity-pid-20", title: "busy-worker", pid: 20)
        let brandNew = RunningAgent(id: "antigravity-pid-30", title: "new-worker", pid: 30)
        let reading = CPUReading(
            totalPercent: 60,
            agentsPercent: 55,
            loadAverage: 8,
            coreCount: 16,
            byAgent: ["a2": 35, "antigravity-pid-30": 20],
            byPID: [20: 35, 30: 20],
            unlistedAgents: [.antigravity: [duplicate, brandNew]]
        )
        let merged = reading.mergedAgents(for: .antigravity, known: [idle, busy])
        #expect(merged.map(\.title) == ["busy-worker", "new-worker", "idle-worker"])
    }

    @Test func groupsNonAgentAppBundlesAndAddsUninspectedSystemAsMacOS() {
        // 4 cores, 2s window => 8s capacity.
        // Total CPU = 60%, Claude agent (pid 10) = 10% (0.8s) => Other = 50%.
        // Chrome main + helper renderer = 2.0s (25%); detached node = 0.8s (10%);
        // Remaining 15% (root/system daemons not in `processes`) => "macOS" 15%.
        let claude = RunningAgent(id: "s-1", title: "Session", pid: 10)
        let chromeMain = "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome"
        let chromeHelper = "/Applications/Google Chrome.app/Contents/Frameworks/Google Chrome Framework.framework/Helpers/Google Chrome Helper (Renderer).app/Contents/MacOS/Google Chrome Helper (Renderer)"
        let prev = sample(at: 10, busy: 0, total: 100, cores: 4, processes: [
            ProcessSample(pid: 10, parent: 1, startTimeNs: 1 * sec, selfTimeNs: 0, name: "claude"),
            ProcessSample(pid: 20, parent: 1, startTimeNs: 1 * sec, selfTimeNs: 0, name: "Google Chrome", executable: chromeMain),
            ProcessSample(pid: 21, parent: 20, startTimeNs: 1 * sec, selfTimeNs: 0, name: "Google Chrome Helper", executable: chromeHelper),
            ProcessSample(pid: 30, parent: 1, startTimeNs: 1 * sec, selfTimeNs: 0, name: "node", executable: "/usr/local/bin/node"),
        ])
        let curr = sample(at: 12, busy: 60, total: 200, cores: 4, processes: [
            ProcessSample(pid: 10, parent: 1, startTimeNs: 1 * sec, selfTimeNs: 800_000_000, name: "claude"),
            ProcessSample(pid: 20, parent: 1, startTimeNs: 1 * sec, selfTimeNs: 400_000_000, name: "Google Chrome", executable: chromeMain),
            ProcessSample(pid: 21, parent: 20, startTimeNs: 1 * sec, selfTimeNs: 1_600_000_000, name: "Google Chrome Helper", executable: chromeHelper),
            ProcessSample(pid: 30, parent: 1, startTimeNs: 1 * sec, selfTimeNs: 800_000_000, name: "node", executable: "/usr/local/bin/node"),
        ])
        let reading = CPUAttribution.compute(previous: prev, current: curr, agents: [.claude: [claude]], ownPID: 999)
        #expect(reading.topOther.map(\.name) == ["Google Chrome", "macOS", "node"])
        #expect(abs(reading.topOther[0].percent - 25) < 0.01)
        #expect(abs(reading.topOther[1].percent - 15) < 0.01)
        #expect(abs(reading.topOther[2].percent - 10) < 0.01)
    }

    @Test func excludesAgentChildrenAndOpticianPollsFromOther() {
        // Chrome launched by Codex (pid 41 under codex 40) belongs to Codex, not Other.
        // Optician's own `claude -p /usage` (pid 501 under ownPID 500) must not appear in Other either.
        let codex = RunningAgent(id: "t-1", title: "Browser check", cwd: "/Code/app")
        let chromePath = "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome"
        let prev = sample(at: 10, busy: 0, total: 100, cores: 4, processes: [
            ProcessSample(pid: 40, parent: 1, startTimeNs: 1 * sec, name: "codex", cwd: "/Code/app"),
            ProcessSample(pid: 41, parent: 40, startTimeNs: 2 * sec, selfTimeNs: 0, name: "Google Chrome", executable: chromePath),
            ProcessSample(pid: 500, parent: 1, startTimeNs: 1 * sec, name: "Optician"),
            ProcessSample(pid: 501, parent: 500, startTimeNs: 9 * sec, selfTimeNs: 0, name: "claude"),
        ])
        let curr = sample(at: 12, busy: 25, total: 200, cores: 4, processes: [
            ProcessSample(pid: 40, parent: 1, startTimeNs: 1 * sec, name: "codex", cwd: "/Code/app"),
            ProcessSample(pid: 41, parent: 40, startTimeNs: 2 * sec, selfTimeNs: 2 * sec, name: "Google Chrome", executable: chromePath),
            ProcessSample(pid: 500, parent: 1, startTimeNs: 1 * sec, name: "Optician"),
            ProcessSample(pid: 501, parent: 500, startTimeNs: 9 * sec, selfTimeNs: 1 * sec, name: "claude"),
        ])
        let reading = CPUAttribution.compute(previous: prev, current: curr, agents: [.codex: [codex]], ownPID: 500)
        #expect(abs((reading.byAgent["t-1"] ?? 0) - 25) < 0.01)
        #expect(reading.topOther.isEmpty)
    }

    @Test func doesNotSpikeOtherWhenALongLivedAgentExitsIntoItsShell() {
        // Shell `zsh` (pid 5) reaps exiting `claude` (pid 10) which had 80s lifetime CPU.
        // `zsh` itself did 0s of work in [10, 12], so `zsh` must NOT spike in Other.
        let prev = sample(at: 10, busy: 0, total: 100, cores: 4, processes: [
            ProcessSample(pid: 5, parent: 1, startTimeNs: 1 * sec, selfTimeNs: 0, childTimeNs: 0, name: "zsh"),
            ProcessSample(pid: 10, parent: 5, startTimeNs: 2 * sec, selfTimeNs: 80 * sec, name: "claude"),
        ])
        let curr = sample(at: 12, busy: 10, total: 200, cores: 4, processes: [
            ProcessSample(pid: 5, parent: 1, startTimeNs: 1 * sec, selfTimeNs: 0, childTimeNs: 80 * sec, name: "zsh"),
        ])
        let reading = CPUAttribution.compute(previous: prev, current: curr, agents: [:], ownPID: 999)
        #expect(!reading.topOther.contains { $0.name == "zsh" })
    }

    @Test func extractsOutermostAppBundleName() {
        #expect(CPUAttribution.appName(
            forExecutable: "/Applications/Visual Studio Code.app/Contents/Frameworks/Code Helper (Renderer).app/Contents/MacOS/Code Helper (Renderer)",
            fallback: "Code Helper (Renderer)"
        ) == "Visual Studio Code")
        #expect(CPUAttribution.appName(forExecutable: "/Users/me/.nvm/versions/node/v24/bin/node", fallback: "node") == "node")
    }

    @Test func marksSaturatedOnlyWhenCPUIsActuallyHigh() {
        // High lagging/I/O load average at 30% CPU is not CPU saturation.
        #expect(!CPUReading(totalPercent: 30, agentsPercent: 10, loadAverage: 18, coreCount: 16).isSaturated)
        #expect(!CPUReading(totalPercent: 78, agentsPercent: 50, loadAverage: 12, coreCount: 16).isSaturated)
        #expect(CPUReading(totalPercent: 78, agentsPercent: 50, loadAverage: 16, coreCount: 16).isSaturated)
        #expect(CPUReading(totalPercent: 90, agentsPercent: 60, loadAverage: 10, coreCount: 16).isSaturated)
    }
}

@MainActor
struct CPUStoreTests {
    final class ScriptedSampler: CPUSampler, @unchecked Sendable {
        private let lock = NSLock()
        private var samples: [SystemSample]

        init(_ samples: [SystemSample]) { self.samples = samples }

        func sample() -> SystemSample? {
            lock.withLock { samples.isEmpty ? nil : samples.removeFirst() }
        }
    }

    @Test func producesAReadingOnTheSecondSampleAndResetsCleanly() async {
        let sampler = ScriptedSampler([
            sample(at: 10, busy: 100, total: 1_000),
            sample(at: 12, busy: 175, total: 1_100),
            sample(at: 20, busy: 200, total: 2_000),
            sample(at: 22, busy: 230, total: 2_100),
        ])
        let store = CPUStore(sampler: sampler, ownPID: 999)
        var changes = 0
        store.onChange = { changes += 1 }

        await store.sampleOnce()
        #expect(store.reading == nil)
        #expect(changes == 0)

        await store.sampleOnce()
        #expect(store.reading?.totalPercent == 75)
        #expect(changes == 1)

        // Resetting baseline (e.g. after wake) waits one sample before computing again.
        store.resetBaseline()
        await store.sampleOnce()
        #expect(store.reading?.totalPercent == 75)
        #expect(changes == 1)

        await store.sampleOnce()
        #expect(store.reading?.totalPercent == 30)
        #expect(changes == 2)
    }
}

struct DarwinCPUSamplerTests {
    @Test func readsLiveSystemCountersAndCurrentProcess() throws {
        let sample = try #require(DarwinCPUSampler().sample())
        #expect(sample.coreCount >= 1)
        #expect(sample.hostTicks.total > 0)
        #expect(sample.timestampNs > 0)
        let me = try #require(sample.processes.first { $0.pid == getpid() })
        #expect(me.startTimeNs > 0)
        #expect(!me.name.isEmpty)
    }
}
