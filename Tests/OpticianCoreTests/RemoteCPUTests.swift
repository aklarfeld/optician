import Foundation
import Testing
@testable import OpticianCore

@MainActor
struct RemoteCPUTests {
    let output = Data("""
        CPU usage: 5.23% user, 11.84% sys, 82.91% idle
        CPU usage: 6.19% user, 4.86% sys, 88.93% idle
        """.utf8)

    @Test func requiresAnExplicitHostOrAlias() {
        #expect(RemoteCPUStore(host: nil) == nil)
        for invalid in ["", "  ", "-V", "user@host", "two words", "a\nb", "host;id", "a/b", "host:22"] {
            #expect(RemoteCPUStore(host: invalid) == nil)
        }
        #expect(RemoteCPUStore(host: "build-mac.local") != nil)
    }

    @Test func asksForAggregateCPUWithoutPromptsOrForwarding() async throws {
        let log = RunnerLog()
        let data = output
        let store = try #require(RemoteCPUStore(host: "build-mac", runner: FakeRunner { command in
            log.record(command)
            return CommandResult(status: 0, stdout: data, stderr: Data())
        }))
        await store.refresh()
        let value = try #require(store.percent)
        #expect(abs(value - 11.07) < 0.001)
        let command = try #require(log.commands.first)
        #expect(command.executable.path == "/usr/bin/ssh")
        #expect(command.arguments.contains("-oBatchMode=yes"))
        #expect(command.arguments.contains("-oStrictHostKeyChecking=yes"))
        #expect(command.arguments.contains("-oForwardAgent=no"))
        #expect(command.arguments.contains("-oClearAllForwardings=yes"))
        #expect(Array(command.arguments.dropLast().suffix(2)) == ["--", "build-mac"])
        #expect(command.arguments.last?.contains("-n 0") == true)
        #expect(command.timeout == 10)
    }

    @Test func rejectsMissingIntervalAndInvalidIdlePercentages() {
        let first = "CPU usage: 10% user, 10% sys, 80% idle\n"
        for second in ["", "unavailable", "CPU usage: 1% user, 2% sys, 101% idle", "CPU usage: ???"] {
            #expect(RemoteCPUStore.parse(Data((first + second).utf8)) == nil)
        }
        #expect(RemoteCPUStore.parse(Data((first + "CPU usage: 0% user, 0% sys, 100% idle ").utf8)) == 0)
    }

    @Test func discardsFailedOrExpiredSamplesAndRecovers() async throws {
        let clock = RefreshOnOpenTests.Clock()
        let log = RunnerLog()
        let data = output
        let store = try #require(RemoteCPUStore(host: "build", runner: FakeRunner { command in
            log.record(command)
            return CommandResult(status: log.commands.count == 2 ? 255 : 0, stdout: data, stderr: Data())
        }, now: { clock.now }))
        await store.refresh()
        #expect(store.percent != nil)
        await store.refresh()
        #expect(store.percent == nil)
        await store.refresh()
        #expect(store.percent != nil)
        clock.now.addTimeInterval(60)
        #expect(store.percent == nil)
    }
}
