import Foundation
import Testing
@testable import CodexBarCore

@Suite(.serialized)
struct PiSessionCostScopeTests {
    @Test
    func `Pi scope follows the artifact even when a rewrite preserves size and modification time`() throws {
        let env = try CostUsageTestEnvironment()
        defer { env.cleanup() }
        let url = PiSessionCostCacheIO.cacheFileURL(cacheRoot: env.cacheRoot)
        func scope() -> String? {
            PiSessionCostCacheIO.loadSessionRootsFingerprint(cacheRoot: env.cacheRoot)
        }
        var cache = PiSessionCostCache()
        cache.sessionRootsFingerprint = "first"
        PiSessionCostCacheIO.save(cache: cache, cacheRoot: env.cacheRoot)
        let date = Date(timeIntervalSince1970: 1_700_000_000)
        try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: url.path)
        #expect(scope() == "first")

        let original = try Data(contentsOf: url)
        let text = try #require(String(data: original, encoding: .utf8))
        let replacement = text.replacingOccurrences(of: "first", with: "other")
        let handle = try FileHandle(forWritingTo: url)
        try handle.write(contentsOf: Data(replacement.utf8))
        try handle.close()
        try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: url.path)
        #expect(scope() == "other")

        try original.write(to: url, options: .atomic)
        #expect(scope() == "first")
        // The fingerprint alone is valid, but the rest of the ledger must decode too.
        let malformed = text.replacingOccurrences(of: #""files":{}"#, with: #""files":false"#)
        try Data(malformed.utf8).write(to: url, options: .atomic)
        #expect(scope() == nil)
        cache.version -= 1
        PiSessionCostCacheIO.save(cache: cache, cacheRoot: env.cacheRoot)
        #expect(scope() == nil)
        cache.version = PiSessionCostCacheIO.artifactVersion
        PiSessionCostCacheIO.save(cache: cache, cacheRoot: env.cacheRoot)
        try FileManager.default.removeItem(at: url)
        #expect(scope() == nil)
    }

    @Test
    func `Pi scope preserves literal paths and falls back for large fingerprints`() throws {
        let env = try CostUsageTestEnvironment()
        defer { env.cleanup() }
        var cache = PiSessionCostCache()
        for path in ["/caf\u{e9}", "/cafe\u{301}", String(repeating: "/project", count: 10000)] {
            cache.sessionRootsFingerprint = path
            PiSessionCostCacheIO.save(cache: cache, cacheRoot: env.cacheRoot)
            let actual = try #require(PiSessionCostCacheIO.loadSessionRootsFingerprint(cacheRoot: env.cacheRoot))
            #expect(actual.utf8.elementsEqual(path.utf8))
        }
    }

    @Test
    func `cached pi report rejects a changed root scope`() throws {
        let env = try CostUsageTestEnvironment()
        defer { env.cleanup() }

        let day = try env.makeLocalNoon(year: 2026, month: 4, day: 12)
        let firstRoot = env.root.appendingPathComponent("pi-first", isDirectory: true)
        let secondRoot = env.root.appendingPathComponent("pi-second", isDirectory: true)
        try [firstRoot, secondRoot].forEach {
            try FileManager.default.createDirectory(at: $0, withIntermediateDirectories: true)
        }
        let entry: [String: Any] = [
            "type": "message",
            "timestamp": env.isoString(for: day),
            "message": [
                "role": "assistant",
                "provider": "openai-codex",
                "model": "openai/gpt-5.4",
                "timestamp": Int(day.timeIntervalSince1970 * 1000),
                "usage": ["input": 3, "output": 2, "totalTokens": 5],
            ],
        ]
        try env.jsonl([entry]).write(
            to: firstRoot.appendingPathComponent("2026-04-12T10-00-00-000Z_scope.jsonl"),
            atomically: true,
            encoding: .utf8)

        let firstOptions = PiSessionCostScanner.Options(
            piSessionsRoot: firstRoot,
            cacheRoot: env.cacheRoot,
            refreshMinIntervalSeconds: 0)
        _ = PiSessionCostScanner.loadDailyReport(
            provider: .codex,
            since: day,
            until: day,
            now: day,
            options: firstOptions)

        let secondOptions = PiSessionCostScanner.Options(
            piSessionsRoot: secondRoot,
            cacheRoot: env.cacheRoot,
            refreshMinIntervalSeconds: 3600)
        let cached = PiSessionCostScanner.loadCachedDailyReportResult(
            provider: .codex,
            since: day,
            until: day,
            now: day,
            cacheRoot: env.cacheRoot,
            calendar: secondOptions.calendar,
            options: secondOptions)
        #expect(cached == nil)
    }
}
