import Foundation
import Testing
@testable import OpticianCore

@MainActor
struct ToolSelectionTests {
    let focused = ToolSelection {
        switch $0 {
        case .codex: .menuBar
        case .claude: .panelOnly
        case .antigravity: .off
        }
    }

    @Test func defaultsKeepAllThreeToolsInOrder() {
        #expect(ToolSelection().menuBar == [.claude, .codex, .antigravity])
        #expect(ToolSelection().tracked == Provider.allCases)
    }

    @Test func panelOnlyKeepsReadingsButDoesNotNotify() async {
        let sources = Provider.allCases.map { ScriptedSource($0, .success(Readings.usage(80)), .success(Readings.usage(95))) }
        let store = UsageStore(sources: sources, selection: focused)
        var received: [UsageAlert] = []
        store.onAlert = { received.append($0) }
        await store.refresh()
        await store.refresh()
        #expect(store.menuBarProviders == [.codex])
        #expect(store.providers == [.codex, .claude])
        #expect(store.states[.claude]?.usage?.headlinePercent == 95)
        #expect(received.map(\.title) == ["Codex Weekly at 95%"])
        store.setSelection(ToolSelection { _ in .panelOnly })
        #expect(store.menuBarProviders.isEmpty)
        #expect(store.states[.codex]?.usage?.headlinePercent == 95)
    }

    @Test func unavailableMenuBarToolDoesNotPromotePanelOnlyTool() async {
        let store = UsageStore(sources: [
            CountingSource(provider: .codex, result: .failure(.notInstalled("missing"))),
            CountingSource(provider: .claude, result: .success(sampleUsage)),
        ], selection: focused)
        await store.refresh()
        #expect(store.menuBarProviders == [.codex])
        store.setSelection(ToolSelection())
        #expect(store.menuBarProviders == [.claude])
    }

    @Test func switchingOffDuringRefreshDiscardsTheLateReading() async {
        let store = UsageStore(sources: [CountingSource(provider: .codex, result: .success(sampleUsage))])
        store.onChange = {
            if store.isRefreshing { store.setSelection(ToolSelection { _ in .off }) }
        }
        await store.refresh()
        #expect(store.states.isEmpty)
        #expect(store.menuBarProviders.isEmpty)
        store.onChange = nil
    }

    @Test func offSkipsUsageAndAgentCommandsUntilEnabled() async {
        let source = CountingSource(provider: .antigravity, result: .success(sampleUsage))
        let store = UsageStore(sources: [source], selection: focused)
        let runner = RunnerLog()
        let agents = AgentStore(sources: [ClaudeAgentSource(tools: FixedTools(), runner: FakeRunner { command in
            runner.record(command)
            return CommandResult(status: 0, stdout: Data("[]".utf8), stderr: Data())
        })], selection: ToolSelection { _ in .off })
        await store.refresh()
        await store.refreshStale(olderThan: 0)
        await agents.refresh()
        #expect(await source.counter.count == 0)
        #expect(runner.commands.isEmpty)
        store.setSelection(ToolSelection())
        agents.setSelection(focused)
        await store.refresh()
        await agents.refresh()
        #expect(await source.counter.count == 1)
        #expect(runner.commands.count == 1)
        store.setSelection(focused)
        agents.setSelection(ToolSelection { _ in .off })
        #expect(store.states.isEmpty)
        #expect(agents.providers.isEmpty)
        #expect(agents.agents.isEmpty)
    }
}
