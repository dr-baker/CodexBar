import Foundation
import Testing
@testable import CodexBarCore

struct CodexCostHomeScopeTests {
    @Test
    func `combined homes count unique usage and retain archived sessions`() async throws {
        let env = try CostUsageTestEnvironment()
        defer { env.cleanup() }
        let extra = env.root.appendingPathComponent("t3", isDirectory: true)
        let archive = extra.appendingPathComponent("archived_sessions", isDirectory: true)
        try FileManager.default.createDirectory(at: archive, withIntermediateDirectories: true)
        let day = try #require(ISO8601DateFormatter().date(from: "2026-08-29T12:00:00Z"))
        let header = CostUsageCodexRequestLedgerTests.header()
        let record = CostUsageCodexRequestLedgerTests.record(
            id: "one", usage: [1000, 200, 100, 40], total: [1000, 200, 100, 40])
        let original = try env.writeCodexSessionFile(
            day: day, filename: "original.jsonl", contents: env.jsonl(header + [record]))
        try FileManager.default.copyItem(at: original, to: archive.appendingPathComponent("mirror.jsonl"))
        let secondHeader: [[String: Any]] = [
            ["type": "session_meta", "timestamp": "2026-08-29T12:00:00Z", "payload": ["id": "other-thread"]],
            [
                "type": "turn_context",
                "timestamp": "2026-08-29T12:00:00Z",
                "payload": ["turn_id": "other-turn", "model": "gpt-5.4"],
            ],
        ]
        var other = CostUsageCodexRequestLedgerTests.record(
            id: "two", owner: "other-thread", usage: [2000, 400, 200, 80], total: [2000, 400, 200, 80])
        var otherPayload = try #require(other["payload"] as? [String: Any])
        otherPayload["turn_id"] = "other-turn"
        other["payload"] = otherPayload
        try env.jsonl(secondHeader + [other]).write(
            to: archive.appendingPathComponent("unique.jsonl"), atomically: true, encoding: .utf8)
        let options = CodexCostHomeScope.applying(
            [extra.path], to: .init(), ambientHome: env.codexHomeRoot, cacheBase: env.cacheRoot)
        let now = day.addingTimeInterval(36000)
        let result = try await CostUsageFetcher.loadTokenSnapshot(
            provider: .codex,
            environment: [:],
            now: now,
            forceRefresh: true,
            historyDays: 1,
            allowPricingRefresh: false,
            includePiSessions: false,
            scannerOptions: options)
        #expect(result.sessionTokens == 3300)
        #expect(try #require(result.sessionCostUSD) > 0)
        let cached = await CostUsageFetcher.loadCachedCodexTokenSnapshot(
            now: now, historyDays: 1, includePiSessions: false, scannerOptions: options)
        #expect(cached?.sessionTokens == 3300)
        #if canImport(SQLite3)
        let trace = extra.appendingPathComponent("logs_2.sqlite")
        try CostUsageScannerCodexPriorityTests.createTestLogsDatabase(at: trace)
        try CostUsageScannerCodexPriorityTests.insertTestLog(
            dbURL: trace,
            timestamp: "2026-08-29T15:59:00Z",
            body: "thread_id=other-thread turn.id=other-turn websocket request: " +
                #"{"type":"response.create","model":"gpt-5.4","service_tier":"priority"}"#)
        let priority = try await CostUsageFetcher.loadTokenSnapshot(
            provider: .codex,
            environment: [:],
            now: now,
            forceRefresh: true,
            historyDays: 1,
            allowPricingRefresh: false,
            includePiSessions: false,
            scannerOptions: options)
        #expect(priority.sessionTokens == result.sessionTokens)
        #expect(try #require(priority.sessionCostUSD) > #require(result.sessionCostUSD))
        #endif
    }

    @Test
    func `combined scope normalizes aliases and leaves explicit accounts isolated`() throws {
        let env = try CostUsageTestEnvironment()
        defer { env.cleanup() }
        let extra = env.root.appendingPathComponent("t3", isDirectory: true)
        try FileManager.default.createDirectory(at: extra, withIntermediateDirectories: true)
        let alias = env.root.appendingPathComponent("t3-alias", isDirectory: true)
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: extra)
        let base = CostUsageScanner.Options()
        let first = CodexCostHomeScope.applying(
            [extra.path], to: base, ambientHome: env.codexHomeRoot, cacheBase: env.cacheRoot)
        let aliases = CodexCostHomeScope.applying(
            [alias.path, extra.path, env.codexHomeRoot.path, "relative"],
            to: base,
            ambientHome: env.codexHomeRoot,
            cacheBase: env.cacheRoot)
        #expect(first.cacheRoot == aliases.cacheRoot)
        #expect(aliases.codexSessionsRoot == nil)
        #expect(CostUsageScanner.codexSessionsRoots(options: aliases).count == 4)
        let explicit = CostUsageScanner.Options(codexSessionsRoot: env.codexSessionsRoot, cacheRoot: env.cacheRoot)
        let isolated = CodexCostHomeScope.applying(
            [extra.path], to: explicit, ambientHome: env.codexHomeRoot, cacheBase: env.cacheRoot)
        #expect(isolated.codexCombinedHomes == nil)
        #expect(isolated.cacheRoot == explicit.cacheRoot)
        var scoped = first
        scoped.codexSessionsRoot = explicit.codexSessionsRoot
        #expect(CostUsageScanner.codexSessionsRoots(options: scoped) ==
            CostUsageScanner.codexSessionsRoots(options: explicit))
        #expect(CodexCostHomeScope.applying(
            [], to: base, ambientHome: env.codexHomeRoot, cacheBase: env.cacheRoot).cacheRoot == nil)
    }

    @Test
    func `cost homes round trip without changing the active login`() throws {
        let data = Data(#"""
        {"version":1,"providers":[{"id":"codex",
        "codexActiveSource":{"kind":"liveSystem"},"codexCostHomePaths":["~/.codex-t3"]}]}
        """#.utf8)
        let config = try CodexBarConfig.decode(from: data)
        let reloaded = try CodexBarConfig.decode(from: config.encodedData())
        #expect(reloaded.providerConfig(for: .codex)?.codexCostHomePaths == ["~/.codex-t3"])
        #expect(reloaded.providerConfig(for: .codex)?.codexActiveSource == .liveSystem)
    }
}
