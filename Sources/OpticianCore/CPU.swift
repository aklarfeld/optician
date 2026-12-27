import Darwin
import Foundation
import Observation

/// Cumulative host CPU ticks from `HOST_CPU_LOAD_INFO`.
public struct HostCPUTicks: Equatable, Sendable {
    public var busy: UInt64
    public var total: UInt64

    public init(busy: UInt64, total: UInt64) {
        self.busy = busy
        self.total = total
    }
}

/// One process's cumulative CPU counters at a point in time.
public struct ProcessSample: Equatable, Sendable {
    public var pid: pid_t
    public var parent: pid_t
    /// Process start timestamp in nanoseconds on the monotonic clock, to tell PID reuse apart.
    public var startTimeNs: UInt64
    /// Cumulative user + system CPU time of this process itself, in nanoseconds.
    public var selfTimeNs: UInt64
    /// Cumulative user + system CPU time of its already-reaped children, in nanoseconds.
    public var childTimeNs: UInt64
    /// Short executable name (e.g. "claude", "codex", "agy", "node").
    public var name: String
    /// Full executable path from `proc_pidpath`, used to group `.app` bundle helpers.
    public var executable: String?
    /// Working directory, populated for agent processes and direct children of Codex.
    public var cwd: String?

    public init(pid: pid_t, parent: pid_t, startTimeNs: UInt64 = 0, selfTimeNs: UInt64 = 0,
                childTimeNs: UInt64 = 0, name: String = "", executable: String? = nil, cwd: String? = nil) {
        self.pid = pid
        self.parent = parent
        self.startTimeNs = startTimeNs
        self.selfTimeNs = selfTimeNs
        self.childTimeNs = childTimeNs
        self.name = name
        self.executable = executable
        self.cwd = cwd
    }

    var totalTimeNs: UInt64 { selfTimeNs &+ childTimeNs }
}

/// One system-wide CPU and process-table sample.
public struct SystemSample: Equatable, Sendable {
    /// Monotonic clock timestamp in nanoseconds.
    public var timestampNs: UInt64
    public var hostTicks: HostCPUTicks
    public var loadAverage: Double
    public var coreCount: Int
    public var processes: [ProcessSample]

    public init(timestampNs: UInt64, hostTicks: HostCPUTicks, loadAverage: Double,
                coreCount: Int, processes: [ProcessSample]) {
        self.timestampNs = timestampNs
        self.hostTicks = hostTicks
        self.loadAverage = loadAverage
        self.coreCount = coreCount
        self.processes = processes
    }
}

/// A non-agent app or process group using CPU ("Other" in the CPU bar).
public struct CPUConsumer: Equatable, Sendable, Identifiable {
    public var id: String { name }
    public var name: String
    /// Share of total Mac CPU (0...100).
    public var percent: Double

    public init(name: String, percent: Double) {
        self.name = name
        self.percent = percent
    }
}

/// Computed Mac CPU usage (% of total machine capacity, 0...100) and how much
/// of it comes from each AI tool, running agent, and non-agent app.
public struct CPUReading: Equatable, Sendable {
    /// Total Mac CPU usage across all cores (0...100).
    public var totalPercent: Double
    /// Share of total Mac CPU used by AI agents and their child processes (0...100).
    public var agentsPercent: Double
    /// 1-minute Unix load average.
    public var loadAverage: Double
    /// Logical CPU core count.
    public var coreCount: Int
    /// Share of Mac CPU used by each tool (Claude, Codex, Antigravity).
    public var byProvider: [Provider: Double]
    /// Share of Mac CPU used by each `RunningAgent.id`.
    public var byAgent: [String: Double]
    /// Share of Mac CPU used by each root agent `pid` (keeps CPU attached if an agent
    /// moves from unlisted to listed between CPU ticks).
    public var byPID: [pid_t: Double]
    /// Busy agent processes not currently in `AgentStore` (e.g. an ephemeral
    /// `codex exec`, a long test run whose Codex thread went quiet, or a newly started worker).
    public var unlistedAgents: [Provider: [RunningAgent]]
    /// Heaviest non-agent CPU consumers (grouped by `.app` bundle or process name,
    /// plus uninspected system/kernel CPU as "macOS"), sorted busiest first.
    public var topOther: [CPUConsumer]

    public init(totalPercent: Double, agentsPercent: Double, loadAverage: Double, coreCount: Int,
                byProvider: [Provider: Double] = [:], byAgent: [String: Double] = [:],
                byPID: [pid_t: Double] = [:], unlistedAgents: [Provider: [RunningAgent]] = [:],
                topOther: [CPUConsumer] = []) {
        self.totalPercent = totalPercent
        self.agentsPercent = agentsPercent
        self.loadAverage = loadAverage
        self.coreCount = coreCount
        self.byProvider = byProvider
        self.byAgent = byAgent
        self.byPID = byPID
        self.unlistedAgents = unlistedAgents
        self.topOther = topOther
    }

    public var otherPercent: Double { max(0, totalPercent - agentsPercent) }
    public var severity: Severity { Severity(percent: totalPercent) }

    /// True when CPU is maxed out (>= 90%), or heavily loaded (>= 75%) with a full run queue.
    public var isSaturated: Bool {
        severity == .critical || (severity == .warning && loadAverage >= Double(max(1, coreCount)))
    }

    /// CPU percent attributed to `agent`, falling back to its PID if its id changed.
    public func percent(for agent: RunningAgent) -> Double {
        if let direct = byAgent[agent.id] { return direct }
        if let pid = agent.pid, let pidPercent = byPID[pid] { return pidPercent }
        return 0
    }

    /// Whole percentages that always add up (`agents + other == total`).
    public var roundedBreakdown: (total: Int, agents: Int, other: Int) {
        let total = max(0, min(100, Int(totalPercent.rounded())))
        let agents = max(0, min(total, Int(agentsPercent.rounded())))
        return (total, agents, max(0, total - agents))
    }

    /// Merges known `AgentStore` agents with any busy unlisted agent processes
    /// (deduping by PID), with the heaviest CPU consumers first.
    public func mergedAgents(for provider: Provider, known: [RunningAgent]) -> [RunningAgent] {
        let knownPIDs = Set(known.compactMap(\.pid))
        let extras = (unlistedAgents[provider] ?? []).filter { extra in
            guard let pid = extra.pid else { return true }
            return !knownPIDs.contains(pid)
        }
        return (known + extras).enumerated().sorted { a, b in
            let cpuA = percent(for: a.element).rounded()
            let cpuB = percent(for: b.element).rounded()
            if cpuA != cpuB { return cpuA > cpuB }
            return a.offset < b.offset
        }.map(\.element)
    }

    /// Total visible agents across all providers (known + any busy unlisted processes).
    public func totalAgents(providers: [Provider], known: [Provider: [RunningAgent]]) -> Int {
        providers.reduce(0) { $0 + mergedAgents(for: $1, known: known[$1] ?? []).count }
    }
}

/// Computes system CPU usage and attributes process-tree CPU to running agents.
public enum CPUAttribution {
    /// Minimum % of total Mac CPU before an unlisted agent process is surfaced on its own.
    static let unlistedThreshold: Double = 0.5

    public static func provider(forProcessName name: String) -> Provider? {
        switch name {
        case "claude": .claude
        case "codex": .codex
        case "agy", "antigravity": .antigravity
        default: nil
        }
    }

    public static func compute(
        previous: SystemSample,
        current: SystemSample,
        agents: [Provider: [RunningAgent]],
        ownPID: pid_t = getpid(),
        tracked: Set<Provider> = Set(Provider.allCases)
    ) -> CPUReading {
        func trackedProvider(_ name: String) -> Provider? {
            guard let tool = provider(forProcessName: name), tracked.contains(tool) else { return nil }
            return tool
        }

        let deltaTotal = current.hostTicks.total >= previous.hostTicks.total
            ? current.hostTicks.total - previous.hostTicks.total : 0
        let deltaBusy = current.hostTicks.busy >= previous.hostTicks.busy
            ? current.hostTicks.busy - previous.hostTicks.busy : 0
        let totalPercent = deltaTotal > 0
            ? min(100, max(0, (Double(deltaBusy) / Double(deltaTotal)) * 100))
            : 0

        let dtNs = current.timestampNs > previous.timestampNs ? current.timestampNs - previous.timestampNs : 0
        let cores = max(1, current.coreCount)
        let (maxProduct, overflow) = dtNs.multipliedReportingOverflow(by: UInt64(cores))
        let maxCpuNs = overflow ? UInt64.max : maxProduct

        func macPercent(_ cpuNs: UInt64) -> Double {
            guard dtNs > 0 else { return 0 }
            let clamped = min(cpuNs, maxCpuNs)
            return min(100, (Double(clamped) / (Double(dtNs) * Double(cores))) * 100)
        }

        let currByPID = Dictionary(current.processes.map { ($0.pid, $0) }, uniquingKeysWith: { _, latest in latest })
        let prevByPID = Dictionary(previous.processes.map { ($0.pid, $0) }, uniquingKeysWith: { _, latest in latest })
        let currChildren = childrenMap(Array(currByPID.values))
        let prevChildren = childrenMap(Array(prevByPID.values))

        func isOwnProcess(_ pid: pid_t) -> Bool {
            hasAncestor(pid, matching: { $0 == ownPID }, in: currByPID)
        }

        // Known agents with direct PIDs (Claude sessions, Antigravity workers).
        var knownByPID: [pid_t: (provider: Provider, agent: RunningAgent)] = [:]
        for (provider, list) in agents where tracked.contains(provider) {
            for agent in list {
                guard let pid = agent.pid, currByPID[pid] != nil, !isOwnProcess(pid) else { continue }
                knownByPID[pid] = (provider, agent)
            }
        }

        // All processes that represent any agent executable or known agent PID.
        let allAgentPIDs = Set(current.processes.compactMap { proc -> pid_t? in
            guard !isOwnProcess(proc.pid) else { return nil }
            if knownByPID[proc.pid] != nil || trackedProvider(proc.name) != nil { return proc.pid }
            return nil
        })

        // Extra top-level agent roots: agent processes not already listed by PID and not
        // nested inside another agent's process tree (e.g. `agy` spawning `codex exec`
        // credits `agy`, and `codex` daemon children stay inside their parent `codex`).
        var extraRootsByProvider: [Provider: [pid_t]] = [:]
        for proc in current.processes {
            guard knownByPID[proc.pid] == nil,
                  !isOwnProcess(proc.pid),
                  let provider = trackedProvider(proc.name) else { continue }
            let nestedInAgent = hasStrictAncestor(proc.pid, matching: { allAgentPIDs.contains($0) }, in: currByPID)
            guard !nestedInAgent else { continue }
            extraRootsByProvider[provider, default: []].append(proc.pid)
        }

        // Stop subtree traversal at any distinct root so nested known sessions don't double-count.
        let allRoots = Set(knownByPID.keys).union(extraRootsByProvider.values.flatMap { $0 })

        func subtreeDeltaNs(root: pid_t, excluding: Set<pid_t>) -> UInt64 {
            Self.subtreeDeltaNs(
                root: root,
                excluding: excluding,
                previousTimestampNs: previous.timestampNs,
                prevByPID: prevByPID,
                prevChildren: prevChildren,
                currByPID: currByPID,
                currChildren: currChildren
            )
        }

        var byProvider: [Provider: Double] = [:]
        var byAgent: [String: Double] = [:]
        var byPID: [pid_t: Double] = [:]
        var unlistedAgents: [Provider: [RunningAgent]] = [:]

        // 1. Attribute every known agent with a direct PID.
        for (pid, entry) in knownByPID {
            let pct = macPercent(subtreeDeltaNs(root: pid, excluding: allRoots))
            byAgent[entry.agent.id, default: 0] += pct
            byPID[pid] = pct
            byProvider[entry.provider, default: 0] += pct
        }

        // 2. Attribute extra top-level roots for Claude and Antigravity (e.g. one-shot
        //    `claude -p` or a freshly launched `agy` worker before AgentStore's next poll).
        for provider in [Provider.claude, .antigravity] {
            for pid in (extraRootsByProvider[provider] ?? []).sorted() {
                let pct = macPercent(subtreeDeltaNs(root: pid, excluding: allRoots))
                byProvider[provider, default: 0] += pct
                byPID[pid] = pct
                if pct >= unlistedThreshold, let proc = currByPID[pid] {
                    let id = "\(provider.rawValue)-pid-\(pid)"
                    let title = folderName(proc.cwd) ?? proc.name
                    unlistedAgents[provider, default: []].append(
                        RunningAgent(id: id, title: title, pid: pid, cwd: proc.cwd)
                    )
                    byAgent[id] = pct
                }
            }
        }

        // 3. Attribute Codex roots (Codex's `thread/list` has no PIDs, only CWDs).
        let codexRoots = (extraRootsByProvider[.codex] ?? []).sorted()
        let codexAgents = tracked.contains(.codex) ? agents[.codex] ?? [] : []
        attributeCodex(
            roots: codexRoots,
            threads: codexAgents,
            allRoots: allRoots,
            currByPID: currByPID,
            currChildren: currChildren,
            subtreeDeltaNs: subtreeDeltaNs,
            macPercent: macPercent,
            byProvider: &byProvider,
            byAgent: &byAgent,
            byPID: &byPID,
            unlistedAgents: &unlistedAgents
        )

        let rawAgentsPercent = byProvider.values.reduce(0, +)
        let agentsPercent = min(totalPercent, rawAgentsPercent)
        let otherPercent = max(0, totalPercent - agentsPercent)

        // Collect all PIDs belonging to agent subtrees so non-agent ("Other") breakdown
        // never double-counts agents or their child tools.
        var agentPIDs: Set<pid_t> = []
        for root in allRoots {
            let (tree, _) = collectSubtree(root: root, children: currChildren, excluding: allRoots)
            agentPIDs.formUnion(tree)
        }

        let topOther = computeTopOther(
            otherPercent: otherPercent,
            agentPIDs: agentPIDs,
            isOwnProcess: isOwnProcess,
            previousTimestampNs: previous.timestampNs,
            prevByPID: prevByPID,
            prevChildren: prevChildren,
            currByPID: currByPID,
            macPercent: macPercent
        )

        return CPUReading(
            totalPercent: totalPercent,
            agentsPercent: agentsPercent,
            loadAverage: current.loadAverage,
            coreCount: cores,
            byProvider: byProvider,
            byAgent: byAgent,
            byPID: byPID,
            unlistedAgents: unlistedAgents,
            topOther: topOther
        )
    }

    /// Turns a bundle path such as `/Applications/Google Chrome.app/Contents/.../Helper.app/...`
    /// into its outermost app name (`Google Chrome`), falling back to the executable name.
    public static func appName(forExecutable path: String?, fallback: String) -> String {
        if let path {
            for component in path.split(separator: "/") where component.hasSuffix(".app") {
                let name = String(component.dropLast(4))
                if !name.isEmpty { return name }
            }
        }
        return fallback.isEmpty ? "Unknown" : fallback
    }

    /// Groups non-agent CPU by app bundle / process name, adding uninspected root/kernel
    /// system CPU (WindowServer, kernel_task, Spotlight daemons) as "macOS".
    private static func computeTopOther(
        otherPercent: Double,
        agentPIDs: Set<pid_t>,
        isOwnProcess: (pid_t) -> Bool,
        previousTimestampNs: UInt64,
        prevByPID: [pid_t: ProcessSample],
        prevChildren: [pid_t: [pid_t]],
        currByPID: [pid_t: ProcessSample],
        macPercent: (UInt64) -> Double
    ) -> [CPUConsumer] {
        guard otherPercent >= unlistedThreshold else { return [] }

        var byApp: [String: Double] = [:]
        for proc in currByPID.values {
            guard !agentPIDs.contains(proc.pid), !isOwnProcess(proc.pid) else { continue }
            let deltaNs = nonAgentDeltaNs(
                proc: proc,
                previousTimestampNs: previousTimestampNs,
                prevByPID: prevByPID,
                prevChildren: prevChildren,
                currByPID: currByPID
            )
            guard deltaNs > 0 else { continue }
            let pct = macPercent(deltaNs)
            let label = appName(forExecutable: proc.executable, fallback: proc.name)
            byApp[label, default: 0] += pct
        }

        let inspectedSum = byApp.values.reduce(0, +)
        if inspectedSum > otherPercent, inspectedSum > 0 {
            let scale = otherPercent / inspectedSum
            for key in byApp.keys { byApp[key]? *= scale }
        } else {
            let uninspected = otherPercent - inspectedSum
            if uninspected >= unlistedThreshold {
                byApp["macOS", default: 0] += uninspected
            }
        }

        return byApp
            .filter { $0.value >= unlistedThreshold }
            .sorted { a, b in
                if a.value != b.value { return a.value > b.value }
                return a.key < b.key
            }
            .prefix(5)
            .map { CPUConsumer(name: $0.key, percent: $0.value) }
    }

    /// CPU delta for a single non-agent process, including short-lived children it reaped
    /// without spiking when a long-lived pre-existing child exits.
    private static func nonAgentDeltaNs(
        proc: ProcessSample,
        previousTimestampNs: UInt64,
        prevByPID: [pid_t: ProcessSample],
        prevChildren: [pid_t: [pid_t]],
        currByPID: [pid_t: ProcessSample]
    ) -> UInt64 {
        guard let prev = prevByPID[proc.pid], prev.startTimeNs == proc.startTimeNs else {
            return proc.startTimeNs >= previousTimestampNs && proc.startTimeNs > 0 ? proc.totalTimeNs : 0
        }
        let ownDelta = proc.selfTimeNs > prev.selfTimeNs ? proc.selfTimeNs - prev.selfTimeNs : 0
        let rawChildDelta = proc.childTimeNs > prev.childTimeNs ? proc.childTimeNs - prev.childTimeNs : 0
        guard rawChildDelta > 0 else { return ownDelta }

        // Subtract the prior lifetime CPU of any direct child from `previous` that exited,
        // so reaping a long-lived child (such as a quitting agent) never causes a fake spike.
        var reapedPrior: UInt64 = 0
        for childPID in prevChildren[proc.pid] ?? [] {
            guard let prevChild = prevByPID[childPID] else { continue }
            let stillAlive = currByPID[childPID]?.startTimeNs == prevChild.startTimeNs
            if !stillAlive {
                reapedPrior &+= goneSubtreeTotal(
                    root: childPID, prevByPID: prevByPID, prevChildren: prevChildren, currByPID: currByPID
                )
            }
        }
        let newChildDelta = rawChildDelta > reapedPrior ? rawChildDelta - reapedPrior : 0
        return ownDelta &+ newChildDelta
    }

    private static func goneSubtreeTotal(
        root: pid_t,
        prevByPID: [pid_t: ProcessSample],
        prevChildren: [pid_t: [pid_t]],
        currByPID: [pid_t: ProcessSample]
    ) -> UInt64 {
        var total: UInt64 = 0
        var stack = [root]
        var seen: Set<pid_t> = [root]
        while let pid = stack.popLast() {
            guard let prev = prevByPID[pid] else { continue }
            let stillAlive = currByPID[pid]?.startTimeNs == prev.startTimeNs
            if !stillAlive {
                total &+= prev.totalTimeNs
            }
            for child in prevChildren[pid] ?? [] where seen.insert(child).inserted {
                stack.append(child)
            }
        }
        return total
    }

    private static func attributeCodex(
        roots: [pid_t],
        threads: [RunningAgent],
        allRoots: Set<pid_t>,
        currByPID: [pid_t: ProcessSample],
        currChildren: [pid_t: [pid_t]],
        subtreeDeltaNs: (pid_t, Set<pid_t>) -> UInt64,
        macPercent: (UInt64) -> Double,
        byProvider: inout [Provider: Double],
        byAgent: inout [String: Double],
        byPID: inout [pid_t: Double],
        unlistedAgents: inout [Provider: [RunningAgent]]
    ) {
        if threads.isEmpty {
            // No active threads from `thread/list`, e.g. `codex exec` or a long test run.
            for pid in roots {
                let pct = macPercent(subtreeDeltaNs(pid, allRoots))
                byProvider[.codex, default: 0] += pct
                byPID[pid] = pct
                if pct >= unlistedThreshold {
                    let id = "codex-pid-\(pid)"
                    let cwd = busiestCommandCWD(under: pid, currByPID: currByPID, currChildren: currChildren,
                                                allRoots: allRoots, subtreeDeltaNs: subtreeDeltaNs)
                        ?? currByPID[pid]?.cwd
                    let title = folderName(cwd) ?? "codex"
                    unlistedAgents[.codex, default: []].append(
                        RunningAgent(id: id, title: title, pid: pid, cwd: cwd)
                    )
                    byAgent[id] = pct
                }
            }
            return
        }

        if threads.count == 1 {
            // One active Codex thread: all top-level Codex CPU belongs to it.
            let totalPct = roots.reduce(0.0) { total, pid in
                let pct = macPercent(subtreeDeltaNs(pid, allRoots))
                byPID[pid] = pct
                return total + pct
            }
            byProvider[.codex, default: 0] += totalPct
            byAgent[threads[0].id, default: 0] += totalPct
            return
        }

        // Multiple Codex threads: match each root's command children (e.g. shells spawned
        // by a shared `codex app-server --managed-daemon`) by CWD first, then the root itself.
        for pid in roots {
            let rootPct = macPercent(subtreeDeltaNs(pid, allRoots))
            byPID[pid] = rootPct
            byProvider[.codex, default: 0] += rootPct
            guard rootPct > 0 else { continue }

            let commands = commandChildren(ofCodexRoot: pid, currByPID: currByPID, currChildren: currChildren, excluding: allRoots)
            var matchedThreads: Set<String> = []
            var attributedPct: Double = 0

            for child in commands {
                guard let childCWD = currByPID[child]?.cwd,
                      let thread = uniqueThread(matching: childCWD, in: threads) else { continue }
                let childPct = macPercent(subtreeDeltaNs(child, allRoots))
                byAgent[thread.id, default: 0] += childPct
                attributedPct += childPct
                matchedThreads.insert(thread.id)
            }

            let remainder = max(0, rootPct - attributedPct)
            if remainder > 0,
               let rootCWD = currByPID[pid]?.cwd,
               let thread = uniqueThread(matching: rootCWD, in: threads),
               matchedThreads.isEmpty || matchedThreads == [thread.id] {
                byAgent[thread.id, default: 0] += remainder
            }
        }
    }

    /// Walks down any nested `codex` daemon processes under `root` and returns their
    /// direct non-`codex` command children (e.g. `zsh` running a tool call).
    private static func commandChildren(
        ofCodexRoot root: pid_t,
        currByPID: [pid_t: ProcessSample],
        currChildren: [pid_t: [pid_t]],
        excluding: Set<pid_t>
    ) -> [pid_t] {
        var queue = [root]
        var seen: Set<pid_t> = [root]
        var commands: [pid_t] = []
        while let pid = queue.popLast() {
            for child in currChildren[pid] ?? [] {
                guard !excluding.contains(child), seen.insert(child).inserted else { continue }
                if currByPID[child]?.name == "codex" {
                    queue.append(child)
                } else {
                    commands.append(child)
                }
            }
        }
        return commands
    }

    /// The CWD of the heaviest command child under a Codex root, so an unlisted
    /// shared Codex daemon titles itself by the project currently compiling/testing.
    private static func busiestCommandCWD(
        under root: pid_t,
        currByPID: [pid_t: ProcessSample],
        currChildren: [pid_t: [pid_t]],
        allRoots: Set<pid_t>,
        subtreeDeltaNs: (pid_t, Set<pid_t>) -> UInt64
    ) -> String? {
        let commands = commandChildren(ofCodexRoot: root, currByPID: currByPID, currChildren: currChildren, excluding: allRoots)
        return commands
            .compactMap { child -> (String, UInt64)? in
                guard let cwd = currByPID[child]?.cwd else { return nil }
                return (cwd, subtreeDeltaNs(child, allRoots))
            }
            .max { $0.1 < $1.1 }?
            .0
    }

    /// Returns the single thread whose `cwd` best matches `path` (exact match, or
    /// longest enclosing parent path). Returns nil if none matches or two threads tie.
    static func uniqueThread(matching path: String, in threads: [RunningAgent]) -> RunningAgent? {
        let target = normalizedPath(path)
        var bestLength = -1
        var best: RunningAgent?
        var tied = false
        for thread in threads {
            guard let rawCWD = thread.cwd else { continue }
            let cwd = normalizedPath(rawCWD)
            let matches = target == cwd || target.hasPrefix(cwd == "/" ? "/" : cwd + "/")
            guard matches else { continue }
            if cwd.count > bestLength {
                bestLength = cwd.count
                best = thread
                tied = false
            } else if cwd.count == bestLength {
                tied = true
            }
        }
        return tied ? nil : best
    }

    private static func normalizedPath(_ path: String) -> String {
        var trimmed = path
        while trimmed.count > 1 && trimmed.hasSuffix("/") { trimmed.removeLast() }
        return trimmed
    }

    private static func folderName(_ path: String?) -> String? {
        guard let path, !path.isEmpty else { return nil }
        let name = URL(fileURLWithPath: path).lastPathComponent
        return name.isEmpty || name == "/" ? nil : name
    }

    /// Exact CPU nanoseconds spent by `root` and its descendants between `previous` and
    /// `current`, using `selfTimeNs + childTimeNs` conservation so short-lived children
    /// reaped inside the window are neither missed nor double-counted.
    static func subtreeDeltaNs(
        root: pid_t,
        excluding: Set<pid_t>,
        previousTimestampNs: UInt64,
        prevByPID: [pid_t: ProcessSample],
        prevChildren: [pid_t: [pid_t]],
        currByPID: [pid_t: ProcessSample],
        currChildren: [pid_t: [pid_t]]
    ) -> UInt64 {
        guard let currRoot = currByPID[root] else { return 0 }
        let (currTree, _) = collectSubtree(root: root, children: currChildren, excluding: excluding)
        let currSum = currTree.reduce(UInt64(0)) { $0 &+ (currByPID[$1]?.totalTimeNs ?? 0) }

        // Brand-new process born inside this interval: its entire cumulative CPU is new.
        guard let prevRoot = prevByPID[root], prevRoot.startTimeNs == currRoot.startTimeNs else {
            return currRoot.startTimeNs >= previousTimestampNs && currRoot.startTimeNs > 0 ? currSum : 0
        }

        let (prevTree, excludedUnderPrev) = collectSubtree(root: root, children: prevChildren, excluding: excluding)
        var prevSum: UInt64 = 0
        for pid in prevTree {
            guard let prevProc = prevByPID[pid] else { continue }
            // A process still alive outside this subtree was reparented out (not reaped here),
            // so exclude its prior total rather than letting its departure depress the delta.
            if let currProc = currByPID[pid], currProc.startTimeNs == prevProc.startTimeNs, !currTree.contains(pid) {
                continue
            }
            prevSum &+= prevProc.totalTimeNs
        }
        // If a nested excluded root exited and was reaped by this subtree, its lifetime CPU
        // just appeared in its parent's `childTimeNs`; add its prior total to cancel that jump.
        for exPID in excludedUnderPrev {
            guard let prevEx = prevByPID[exPID] else { continue }
            let stillAlive = currByPID[exPID]?.startTimeNs == prevEx.startTimeNs
            if !stillAlive {
                let (exTree, _) = collectSubtree(root: exPID, children: prevChildren, excluding: [])
                for pid in exTree { prevSum &+= prevByPID[pid]?.totalTimeNs ?? 0 }
            }
        }
        return currSum > prevSum ? currSum - prevSum : 0
    }

    private static func collectSubtree(
        root: pid_t,
        children: [pid_t: [pid_t]],
        excluding: Set<pid_t>
    ) -> (tree: Set<pid_t>, excludedChildren: [pid_t]) {
        var tree: Set<pid_t> = [root]
        var stack = [root]
        var excludedChildren: [pid_t] = []
        while let pid = stack.popLast() {
            for child in children[pid] ?? [] {
                if excluding.contains(child), child != root {
                    excludedChildren.append(child)
                    continue
                }
                if tree.insert(child).inserted {
                    stack.append(child)
                }
            }
        }
        return (tree, excludedChildren)
    }

    private static func childrenMap(_ processes: [ProcessSample]) -> [pid_t: [pid_t]] {
        var map: [pid_t: [pid_t]] = [:]
        for proc in processes where proc.parent > 0 && proc.parent != proc.pid {
            map[proc.parent, default: []].append(proc.pid)
        }
        return map
    }

    private static func hasAncestor(
        _ pid: pid_t,
        matching predicate: (pid_t) -> Bool,
        in byPID: [pid_t: ProcessSample]
    ) -> Bool {
        var current = pid
        var steps = 0
        while current > 0 && steps < 64 {
            if predicate(current) { return true }
            guard let parent = byPID[current]?.parent, parent != current else { break }
            current = parent
            steps += 1
        }
        return false
    }

    private static func hasStrictAncestor(
        _ pid: pid_t,
        matching predicate: (pid_t) -> Bool,
        in byPID: [pid_t: ProcessSample]
    ) -> Bool {
        guard let parent = byPID[pid]?.parent, parent > 0, parent != pid else { return false }
        return hasAncestor(parent, matching: predicate, in: byPID)
    }
}

/// Samples system CPU ticks, load average, and process CPU counters.
public protocol CPUSampler: Sendable {
    func sample() -> SystemSample?
}

/// Reads Mac CPU counters directly from Mach (`HOST_CPU_LOAD_INFO`) and `libproc`
/// (`PROC_PIDTBSDINFO`, `proc_pid_rusage`), with no child processes spawned.
public struct DarwinCPUSampler: CPUSampler {
    private static let timebase: (numer: UInt64, denom: UInt64) = {
        var info = mach_timebase_info_data_t()
        mach_timebase_info(&info)
        return (UInt64(info.numer), max(1, UInt64(info.denom)))
    }()

    public init() {}

    public func sample() -> SystemSample? {
        guard let hostTicks = Self.readHostTicks() else { return nil }
        let timestampNs = Self.ticksToNs(mach_absolute_time())
        var loads = [Double](repeating: 0, count: 3)
        let load1m = getloadavg(&loads, 3) >= 1 ? loads[0] : 0
        let coreCount = max(1, ProcessInfo.processInfo.activeProcessorCount)
        let processes = Self.readProcesses()
        return SystemSample(
            timestampNs: timestampNs,
            hostTicks: hostTicks,
            loadAverage: load1m,
            coreCount: coreCount,
            processes: processes
        )
    }

    private static func readHostTicks() -> HostCPUTicks? {
        var info = host_cpu_load_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<host_cpu_load_info_data_t>.size / MemoryLayout<integer_t>.size)
        let kr = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                host_statistics(mach_host_self(), HOST_CPU_LOAD_INFO, $0, &count)
            }
        }
        guard kr == KERN_SUCCESS else { return nil }
        let user = UInt64(info.cpu_ticks.0)
        let system = UInt64(info.cpu_ticks.1)
        let idle = UInt64(info.cpu_ticks.2)
        let nice = UInt64(info.cpu_ticks.3)
        let busy = user &+ system &+ nice
        return HostCPUTicks(busy: busy, total: busy &+ idle)
    }

    private static func readProcesses() -> [ProcessSample] {
        var pids = [pid_t](repeating: 0, count: 8_192)
        let count = Int(proc_listallpids(&pids, Int32(pids.count * MemoryLayout<pid_t>.size)))
        var samples: [ProcessSample] = []
        samples.reserveCapacity(max(0, count))
        var seen: Set<pid_t> = []
        var codexPIDs: Set<pid_t> = []

        let bsdSize = Int32(MemoryLayout<proc_bsdinfo>.size)
        var pathBuf = [CChar](repeating: 0, count: Int(MAXPATHLEN) * 4)
        for pid in pids.prefix(max(0, count)) where pid > 0 && seen.insert(pid).inserted {
            var bsd = proc_bsdinfo()
            guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &bsd, bsdSize) == bsdSize else { continue }

            var ru = rusage_info_v4()
            let rusageOK = withUnsafeMutablePointer(to: &ru) { ptr in
                proc_pid_rusage(pid, RUSAGE_INFO_V4,
                                UnsafeMutableRawPointer(ptr).assumingMemoryBound(to: rusage_info_t?.self)) == 0
            }
            guard rusageOK else { continue }

            let pbiName = withUnsafeBytes(of: bsd.pbi_name) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
            let name = pbiName.isEmpty
                ? withUnsafeBytes(of: bsd.pbi_comm) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
                : pbiName
            if name == "codex" { codexPIDs.insert(pid) }

            let pathLen = proc_pidpath(pid, &pathBuf, UInt32(pathBuf.count))
            let executable: String? = pathLen > 0
                ? String(decoding: pathBuf.prefix { $0 != 0 }.map(UInt8.init), as: UTF8.self)
                : nil

            samples.append(ProcessSample(
                pid: pid,
                parent: pid_t(bsd.pbi_ppid),
                startTimeNs: ticksToNs(ru.ri_proc_start_abstime),
                selfTimeNs: ticksToNs(ru.ri_user_time &+ ru.ri_system_time),
                childTimeNs: ticksToNs(ru.ri_child_user_time &+ ru.ri_child_system_time),
                name: name,
                executable: executable
            ))
        }

        // Only resolve CWDs for agent processes and direct children of Codex (a handful of PIDs),
        // keeping the fast 3-second poll under a few milliseconds.
        let vnodeSize = Int32(MemoryLayout<proc_vnodepathinfo>.size)
        for index in samples.indices {
            let sample = samples[index]
            let needsCWD = CPUAttribution.provider(forProcessName: sample.name) != nil
                || codexPIDs.contains(sample.parent)
            guard needsCWD else { continue }
            var vnode = proc_vnodepathinfo()
            if proc_pidinfo(sample.pid, PROC_PIDVNODEPATHINFO, 0, &vnode, vnodeSize) == vnodeSize {
                let path = withUnsafeBytes(of: vnode.pvi_cdir.vip_path) {
                    String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self)
                }
                if !path.isEmpty { samples[index].cwd = path }
            }
        }
        return samples
    }

    static func ticksToNs(_ ticks: UInt64) -> UInt64 {
        let (numer, denom) = timebase
        if numer == denom { return ticks }
        let q = ticks / denom
        let r = ticks % denom
        return q &* numer &+ (r &* numer) / denom
    }
}

/// Polls Mac CPU load and attributes it to running agents every few seconds.
@MainActor @Observable
public final class CPUStore {
    public static let interval: TimeInterval = 3

    public private(set) var reading: CPUReading?
    /// Actionable hint based on the last 10 minutes of CPU load, when the Mac has been busy.
    public private(set) var suggestion: CPUSuggestion?
    public var tracked = Set(Provider.allCases) {
        didSet {
            guard tracked != oldValue else { return }
            history.reset()
            suggestion = nil
            reading = nil
        }
    }
    private let sampler: any CPUSampler
    private let agentsProvider: @MainActor () -> [Provider: [RunningAgent]]
    private let ownPID: pid_t
    private let now: @Sendable () -> Date
    @ObservationIgnored private var previous: SystemSample?
    @ObservationIgnored private var history = CPUHistory()
    @ObservationIgnored private var poller: Task<Void, Never>?

    /// Called after every new reading, for the parts of the app outside SwiftUI.
    @ObservationIgnored public var onChange: (() -> Void)?

    public init(
        sampler: any CPUSampler = DarwinCPUSampler(),
        agents: @escaping @MainActor () -> [Provider: [RunningAgent]] = { [:] },
        ownPID: pid_t = getpid(),
        now: @escaping @Sendable () -> Date = Date.init,
        initialReading: CPUReading? = nil,
        initialSuggestion: CPUSuggestion? = nil
    ) {
        self.sampler = sampler
        self.agentsProvider = agents
        self.ownPID = ownPID
        self.now = now
        self.reading = initialReading
        self.suggestion = initialSuggestion
    }

    public func startPolling() {
        guard poller == nil else { return }
        poller = Task {
            await sampleOnce()
            // Take the first real reading quickly after launch so the menu bar doesn't wait.
            try? await Task.sleep(for: .seconds(1))
            while !Task.isCancelled {
                await sampleOnce()
                try? await Task.sleep(for: .seconds(Self.interval))
            }
        }
    }

    /// Drops the prior baseline and history (for example after Mac wake) so the next sample starts fresh.
    public func resetBaseline() {
        previous = nil
        history.reset()
        suggestion = nil
    }

    /// Takes one sample; the second and subsequent samples produce a fresh `CPUReading`.
    public func sampleOnce() async {
        let sampler = self.sampler
        let sample = await Task.detached(priority: .utility) { sampler.sample() }.value
        guard let sample else { return }
        if let previous {
            let currentAgents = agentsProvider()
            let next = CPUAttribution.compute(
                previous: previous,
                current: sample,
                agents: currentAgents,
                ownPID: ownPID,
                tracked: tracked
            )
            let timestamp = now()
            history.record(next, agents: currentAgents, at: timestamp)
            reading = next
            suggestion = history.suggestion(at: timestamp)
            onChange?()
        }
        previous = sample
    }
}
