import Foundation
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif

enum CodexCostHomeScope {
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
        result.codexSessionsRoot = ambient.appendingPathComponent("sessions", isDirectory: true)
        result.codexTraceDatabaseURL = result.codexTraceDatabaseURL
            ?? ambient.appendingPathComponent("logs_2.sqlite", isDirectory: false)
        result.codexAdditionalSessionsRoots = additional
            .map { $0.appendingPathComponent("sessions", isDirectory: true) }
        let identity = ([ambient.path] + additional.map(\.path)).joined(separator: "\u{0}")
        let digest = SHA256.hash(data: Data(identity.utf8)).map { String(format: "%02x", $0) }.joined()
        result.cacheRoot = cacheBase.appendingPathComponent("combined-codex/" + digest, isDirectory: true)
        return result
    }
}

extension CostUsageScanner {
    static func resolveCombinedCodexPriorityTurns(
        databases: [URL],
        cache: CostUsageCache,
        range: CostUsageDayRange,
        forceRescan: Bool) -> CodexPriorityTurnsResolution
    {
        let primary = databases[0]
        if !forceRescan {
            Self.seedCodexPriorityTurnsMemoIfEmpty(cache.codexPriorityTurnsCursor, databaseURL: primary)
        }
        var resolution = CodexPriorityTurnsResolution(turns: [:], validationPending: false)
        for databaseURL in databases {
            if forceRescan { Self.dropCodexPriorityTurnsMemo(databaseURL: databaseURL) }
            let previous = cache.codexPriorityMetadataKey?.components(separatedBy: "|")
                .contains("sqlite:\(databaseURL.standardizedFileURL.path)") == true
            let additional = Self.resolveCodexPriorityTurns(
                databaseURL: databaseURL,
                sinceDayKey: range.scanSinceKey,
                untilDayKey: range.scanUntilKey,
                expectExistingDatabase: previous)
            resolution.turns.merge(additional.turns) { existing, _ in existing }
            if additional.validationPending { resolution.validationPending = true }
        }
        return resolution
    }
}
