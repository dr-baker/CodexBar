import CodexBarCore
import Foundation
import Testing
@testable import CodexBar

@MainActor
struct PlanUtilizationPersistenceTests {
    @Test
    func `a sample leaves restored offline unsupported and plugin histories untouched`() async throws {
        let root = Self.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let disk = PlanUtilizationHistoryStore(directoryURL: root)
        let plugin = try #require(ProviderInstanceID(rawValue: "example-plugin"))
        let initial = Self.buckets(12)
        disk.save([.claude: initial, .antigravity: initial, plugin: initial])
        let future = root.appendingPathComponent("gemini.json")
        try Data(#"{"version":999,"unscoped":[],"accounts":{}}"#.utf8).write(to: future)
        let offline = root.appendingPathComponent("antigravity.json")
        let extended = try String(contentsOf: offline, encoding: .utf8)
            .replacingOccurrences(of: #""version":1"#, with: #""version":1,"extra":true"#)
        #expect(extended.contains("extra"))
        try Data(extended.utf8).write(to: offline)

        let gate = PlanUtilizationHistoryLoadGate()
        let store = UsageStore(
            fetcher: UsageFetcher(environment: [:]),
            browserDetection: BrowserDetection(homeDirectory: root.path, cacheTTL: 0),
            settings: testSettingsStore(suiteName: UUID().uuidString, userDefaults: InMemoryUserDefaults()),
            planUtilizationHistoryStore: disk,
            startupBehavior: .testing,
            environmentBase: ["HOME": root.path],
            planUtilizationHistoryLoadGateForTesting: gate)
        gate.open()
        await store._waitForPlanUtilizationHistoryLoadForTesting()
        #expect(store.planUtilizationHistory == [.claude: initial, .antigravity: initial, plugin: initial])
        let restored = root.appendingPathComponent("claude.json")
        let backup = PlanUtilizationHistoryStore(directoryURL: root.appendingPathComponent("backup"))
        backup.save([.claude: Self.buckets(85)])
        let backupURL = try #require(backup.directoryURL?.appendingPathComponent("claude.json"))
        try Data(contentsOf: backupURL).write(to: restored, options: .atomic)
        let files = [future, offline, restored, root.appendingPathComponent("example-plugin.json")]
        let before = try files.map { try Data(contentsOf: $0) }

        let snapshot = UsageSnapshot(
            primary: RateWindow(usedPercent: 48, windowMinutes: 300, resetsAt: nil, resetDescription: nil),
            secondary: nil,
            updatedAt: Date(timeIntervalSince1970: 1_700_000_000))
        await store.recordPlanUtilizationHistorySample(provider: .codex, snapshot: snapshot, now: snapshot.updatedAt)
        await store.planUtilizationPersistenceCoordinator.waitForPendingWrites()
        let saved = try #require(disk.load()[.codex])
        #expect(!saved.isEmpty)
        #expect(saved == store.planUtilizationHistory[.codex])
        let after = try files.map { try Data(contentsOf: $0) }
        #expect(after == before)
    }

    @Test
    func `incremental writes and empty migrations cannot clobber skipped or externally changed files`() async throws {
        let root = Self.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let disk = PlanUtilizationHistoryStore(directoryURL: root)
        disk.save([.claude: Self.buckets(11)])
        let unsupported = root.appendingPathComponent("codex.json")
        let restored = root.appendingPathComponent("claude.json")
        let invalid = root.appendingPathComponent("gemini.json")
        try Data(#"{"version":999,"unscoped":[],"accounts":{}}"#.utf8).write(to: unsupported)
        try Data("invalid".utf8).write(to: invalid)
        let coordinator = PlanUtilizationHistoryPersistenceCoordinator(store: disk)
        let loaded = await coordinator.load()
        #expect(loaded == [.claude: Self.buckets(11)])
        let current = try Data(contentsOf: restored)
        try (current + Data("\n".utf8)).write(to: restored)
        let files = [unsupported, restored, invalid]
        let before = try files.map { try Data(contentsOf: $0) }

        for buckets in [PlanUtilizationHistoryBuckets(preferredAccountKey: "account"), Self.buckets(42)] {
            for id in [ProviderInstanceID.codex, .claude, .gemini] {
                coordinator.enqueue(buckets, for: id)
            }
            await coordinator.waitForPendingWrites()
            let after = try files.map { try Data(contentsOf: $0) }
            #expect(after == before)
        }
    }

    @Test
    func `failed writes do not block siblings and retry the latest value on a later enqueue`() async throws {
        let root = Self.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let disk = PlanUtilizationHistoryStore(directoryURL: root)
        let coordinator = PlanUtilizationHistoryPersistenceCoordinator(store: disk)
        let obstruction = root.appendingPathComponent("claude.json")
        try FileManager.default.createDirectory(at: obstruction, withIntermediateDirectories: true)
        let marker = obstruction.appendingPathComponent("keep")
        try Data("keep".utf8).write(to: marker)

        coordinator.enqueue(Self.buckets(1), for: .claude)
        coordinator.enqueue(Self.buckets(2), for: .codex)
        await coordinator.waitForPendingWrites()
        #expect(disk.load() == [.codex: Self.buckets(2)])
        coordinator.enqueue(Self.buckets(3), for: .claude)
        await coordinator.waitForPendingWrites()
        #expect(FileManager.default.fileExists(atPath: marker.path))
        try FileManager.default.removeItem(at: obstruction)
        coordinator.enqueue(Self.buckets(4), for: .codex)
        await coordinator.waitForPendingWrites()
        #expect(disk.load() == [.codex: Self.buckets(4), .claude: Self.buckets(3)])
    }

    @Test
    func `failed removal retries after the original file returns`() async throws {
        let root = Self.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let disk = PlanUtilizationHistoryStore(directoryURL: root)
        let coordinator = PlanUtilizationHistoryPersistenceCoordinator(store: disk)
        disk.save([.claude: Self.buckets(12)])
        _ = await coordinator.load()
        let url = root.appendingPathComponent("claude.json")
        let original = root.appendingPathComponent("original")
        try FileManager.default.moveItem(at: url, to: original)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        let marker = url.appendingPathComponent("keep")
        try Data("keep".utf8).write(to: marker)
        coordinator.enqueue(PlanUtilizationHistoryBuckets(), for: .claude)
        await coordinator.waitForPendingWrites()
        #expect(FileManager.default.fileExists(atPath: marker.path))

        try FileManager.default.removeItem(at: url)
        try FileManager.default.moveItem(at: original, to: url)
        coordinator.enqueue(Self.buckets(25), for: .codex)
        await coordinator.waitForPendingWrites()
        #expect(!FileManager.default.fileExists(atPath: url.path))
        #expect(disk.load() == [.codex: Self.buckets(25)])
    }

    @Test
    func `bursts keep the newest value for each provider and scoped removal respects identity metadata`() async throws {
        let root = Self.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let disk = PlanUtilizationHistoryStore(directoryURL: root)
        let coordinator = PlanUtilizationHistoryPersistenceCoordinator(store: disk)
        let plugin = try #require(ProviderInstanceID(rawValue: "example-plugin"))
        let ids = UsageProvider.allCases.map(\.instanceID) + [plugin]
        var expected: [ProviderInstanceID: PlanUtilizationHistoryBuckets] = [:]
        for pass in 1...3 {
            for (index, id) in ids.enumerated() {
                let value = Self.buckets(Double((index + pass) % 100))
                expected[id] = value
                coordinator.enqueue(value, for: id)
            }
            await Task.yield()
        }
        await coordinator.waitForPendingWrites()
        #expect(disk.load() == expected)
        var identity = PlanUtilizationHistoryBuckets()
        identity.invalidateSessionEquivalentWindowPairIdentity(for: nil)
        coordinator.enqueue(identity, for: plugin)
        coordinator.enqueue(PlanUtilizationHistoryBuckets(), for: .codex)
        await coordinator.waitForPendingWrites()
        expected[plugin] = identity
        expected.removeValue(forKey: .codex)
        #expect(disk.load() == expected)
    }

    private static func temporaryDirectory() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    }

    private static func buckets(_ usage: Double) -> PlanUtilizationHistoryBuckets {
        PlanUtilizationHistoryBuckets(unscoped: [
            planSeries(name: .session, windowMinutes: 300, entries: [
                planEntry(at: Date(timeIntervalSince1970: 1_700_000_000), usedPercent: usage),
            ]),
        ])
    }
}
