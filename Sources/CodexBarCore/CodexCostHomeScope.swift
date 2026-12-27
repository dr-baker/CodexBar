import Foundation
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif

enum CodexCostHomeScope {
    struct CombinedHomes {
        let ambient: URL
        let additional: [URL]
    }

    static func configuredOptions(_ options: CostUsageScanner.Options) -> CostUsageScanner.Options {
        // Explicit homes and caches belong to account dashboards or caller-owned scans.
        guard options.codexSessionsRoot == nil, options.cacheRoot == nil else { return options }
        guard !CodexCredentialFileAccess.isTestContext else { return options }
        let config = try? CodexBarConfigStore().load()
        // Provider-specific by design: Codex homes own local sessions independently of the selected quota account.
        return self.applying(
            config?.providerConfig(for: .codex)?.codexCostHomePaths ?? [],
            to: options,
            ambientHome: CodexHomeScope.ambientHomeURL(env: ProcessInfo.processInfo.environment),
            cacheBase: FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first!
                .appendingPathComponent("CodexBar", isDirectory: true))
    }

    static func applying(
        _ homes: [String],
        to options: CostUsageScanner.Options,
        ambientHome: URL,
        cacheBase: URL) -> CostUsageScanner.Options
    {
        guard options.codexSessionsRoot == nil else { return options }
        let ambient = ambientHome.resolvingSymlinksInPath().standardizedFileURL
        var seen: Set<String> = [ambient.path]
        let additional = homes.compactMap { CodexHomeScope.normalizedHomePath($0) }
            .map { URL(fileURLWithPath: $0, isDirectory: true).resolvingSymlinksInPath().standardizedFileURL }
            .filter { seen.insert($0.path).inserted }
            .sorted { $0.path < $1.path }
        guard !additional.isEmpty else { return options }
        var result = options
        result.codexCombinedHomes = CombinedHomes(ambient: ambient, additional: additional)
        let identity = ([ambient.path] + additional.map(\.path)).joined(separator: "\u{0}")
        let digest = SHA256.hash(data: Data(identity.utf8)).map { String(format: "%02x", $0) }.joined()
        result.cacheRoot = cacheBase.appendingPathComponent("combined-codex/" + digest, isDirectory: true)
        return result
    }
}

extension CostUsageScanner {
    /// The primary trace database comes first; its cursor is the only one saved with the ledger.
    static func codexPriorityDatabaseURLs(options: Options) -> [URL] {
        func trace(_ home: URL) -> URL {
            home.appendingPathComponent("logs_2.sqlite", isDirectory: false)
        }
        let homes = options.codexCombinedHomes
        let primary = options.codexTraceDatabaseURL ?? homes.map { trace($0.ambient) }
        return [self.resolvedCodexPriorityDatabaseURL(primary)] + (homes?.additional ?? []).map(trace)
    }

    static func resolveCombinedCodexPriorityTurns(
        databases: [URL],
        cache: CostUsageCache,
        range: CostUsageDayRange,
        forceRescan: Bool) -> CodexPriorityTurnsResolution
    {
        if forceRescan {
            databases.forEach { Self.dropCodexPriorityTurnsMemo(databaseURL: $0) }
        } else {
            seedCodexPriorityTurnsMemoIfEmpty(cache.codexPriorityTurnsCursor, databaseURL: databases[0])
        }
        let observed = Set(cache.codexPriorityMetadataKey?.components(separatedBy: "|") ?? [])
        return Self.resolveCodexPriorityTurns(
            databases: databases,
            sinceDayKey: range.scanSinceKey,
            untilDayKey: range.scanUntilKey,
            expectsDatabase: { observed.contains("sqlite:\($0.standardizedFileURL.path)") })
    }

    /// Turns from every home. An earlier home wins if two of them recorded the same turn.
    static func resolveCodexPriorityTurns(
        databases: [URL],
        sinceDayKey: String,
        untilDayKey: String,
        expectsDatabase: (URL) -> Bool = { _ in false }) -> CodexPriorityTurnsResolution
    {
        var combined = CodexPriorityTurnsResolution(turns: [:], validationPending: false)
        for databaseURL in databases {
            let resolution = Self.resolveCodexPriorityTurns(
                databaseURL: databaseURL,
                sinceDayKey: sinceDayKey,
                untilDayKey: untilDayKey,
                expectExistingDatabase: expectsDatabase(databaseURL))
            combined.turns.merge(resolution.turns) { existing, _ in existing }
            combined.validationPending = combined.validationPending || resolution.validationPending
        }
        return combined
    }
}
