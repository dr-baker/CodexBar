import CodexBarCore
import CryptoKit
import Foundation

struct PlanUtilizationSeriesName: RawRepresentable, Hashable, Codable, ExpressibleByStringLiteral, Sendable {
    let rawValue: String

    init(rawValue: String) {
        self.rawValue = rawValue
    }

    init(stringLiteral value: StringLiteralType) {
        self.rawValue = value
    }

    static let session: Self = "session"
    static let weekly: Self = "weekly"
    static let monthly: Self = "monthly"
    static let opus: Self = "opus"
    static let antigravityGemini: Self = "antigravityGemini"
    static let antigravityClaudeGPT: Self = "antigravityClaudeGPT"
    static let antigravityClaudeGPTSession: Self = "antigravityClaudeGPTSession"
    static let antigravityClaudeGPTWeekly: Self = "antigravityClaudeGPTWeekly"

    var isQuotaObservation: Bool {
        self == .antigravityGemini || self == .antigravityClaudeGPT
    }

    var isAntigravityStructuredSecondary: Bool {
        self == .antigravityClaudeGPTSession || self == .antigravityClaudeGPTWeekly
    }

    func canonicalWindowMinutes(_ windowMinutes: Int) -> Int {
        switch self {
        case .session where (295...305).contains(windowMinutes),
             .antigravityClaudeGPTSession where (295...305).contains(windowMinutes):
            300
        case .weekly where (10070...10090).contains(windowMinutes),
             .antigravityClaudeGPTWeekly where (10070...10090).contains(windowMinutes):
            10080
        default:
            windowMinutes
        }
    }
}

struct PlanUtilizationHistoryEntry: Codable, Equatable, Hashable, Sendable {
    let capturedAt: Date
    let usedPercent: Double
    let resetsAt: Date?

    static func precedes(_ lhs: Self, _ rhs: Self) -> Bool {
        if lhs.capturedAt != rhs.capturedAt {
            return lhs.capturedAt < rhs.capturedAt
        }
        if lhs.usedPercent != rhs.usedPercent {
            return lhs.usedPercent < rhs.usedPercent
        }
        let lhsReset = lhs.resetsAt?.timeIntervalSince1970 ?? Date.distantPast.timeIntervalSince1970
        let rhsReset = rhs.resetsAt?.timeIntervalSince1970 ?? Date.distantPast.timeIntervalSince1970
        return lhsReset < rhsReset
    }
}

struct PlanUtilizationSeriesHistory: Codable, Equatable, Sendable {
    let name: PlanUtilizationSeriesName
    let windowMinutes: Int
    let entries: [PlanUtilizationHistoryEntry]

    /// Zero is reserved for observed quota samples with no advertised reset cadence.
    var hasSupportedCadence: Bool {
        self.windowMinutes > 0 || (self.windowMinutes == 0 && self.name.isQuotaObservation)
    }

    private enum CodingKeys: String, CodingKey {
        case name
        case windowMinutes
        case entries
    }

    init(name: PlanUtilizationSeriesName, windowMinutes: Int, entries: [PlanUtilizationHistoryEntry]) {
        self.init(
            name: name,
            windowMinutes: windowMinutes,
            sortedEntries: entries.sorted(by: PlanUtilizationHistoryEntry.precedes))
    }

    init(name: PlanUtilizationSeriesName, windowMinutes: Int, sortedEntries: [PlanUtilizationHistoryEntry]) {
        self.name = name
        self.windowMinutes = windowMinutes
        self.entries = sortedEntries
    }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let name = try container.decode(PlanUtilizationSeriesName.self, forKey: .name)
        let windowMinutes = try container.decode(Int.self, forKey: .windowMinutes)
        let entries = try container.decode([PlanUtilizationHistoryEntry].self, forKey: .entries)
        self.init(name: name, windowMinutes: windowMinutes, entries: entries)
    }

    var latestCapturedAt: Date? {
        self.entries.last?.capturedAt
    }

    static func precedes(_ lhs: Self, _ rhs: Self) -> Bool {
        if lhs.windowMinutes != rhs.windowMinutes {
            return lhs.windowMinutes < rhs.windowMinutes
        }
        return lhs.name.rawValue < rhs.name.rawValue
    }
}

struct PlanUtilizationHistorySelection {
    let accountKey: String?
    let histories: [PlanUtilizationSeriesHistory]
    let cacheIdentity: String

    init(accountKey: String?, histories: [PlanUtilizationSeriesHistory]) {
        self.accountKey = accountKey
        self.histories = histories
        self.cacheIdentity = "account:\(accountKey ?? UsageStore.planUtilizationUnscopedPreferredKey)"
    }

    private init(accountKey: String?, histories: [PlanUtilizationSeriesHistory], cacheIdentity: String) {
        self.accountKey = accountKey
        self.histories = histories
        self.cacheIdentity = cacheIdentity
    }

    static let unavailable = Self(accountKey: nil, histories: [], cacheIdentity: "unavailable")
}

struct PlanUtilizationHistoryBuckets: Equatable, Sendable {
    var preferredAccountKey: String?
    var unscoped: [PlanUtilizationSeriesHistory] = []
    var accounts: [String: [PlanUtilizationSeriesHistory]] = [:]
    var sessionEquivalentWindowPairIdentities: [String: String] = [:]

    private static let unscopedIdentityKey = "__codexbar_unscoped__"
    private static let invalidatedIdentity = "__codexbar_invalidated__"

    func histories(for accountKey: String?) -> [PlanUtilizationSeriesHistory] {
        guard let accountKey, !accountKey.isEmpty else { return self.unscoped }
        return self.accounts[accountKey] ?? []
    }

    func selection(for accountKey: String?) -> PlanUtilizationHistorySelection {
        PlanUtilizationHistorySelection(accountKey: accountKey, histories: self.histories(for: accountKey))
    }

    mutating func setHistories(_ histories: [PlanUtilizationSeriesHistory], for accountKey: String?) {
        let sorted = histories.sorted(by: PlanUtilizationSeriesHistory.precedes)
        guard let accountKey, !accountKey.isEmpty else {
            self.unscoped = sorted
            return
        }
        if sorted.isEmpty {
            self.accounts.removeValue(forKey: accountKey)
        } else {
            self.accounts[accountKey] = sorted
        }
    }

    func sessionEquivalentWindowPairIdentity(for accountKey: String?) -> String? {
        self.sessionEquivalentWindowPairIdentities[Self.identityKey(for: accountKey)]
    }

    mutating func setSessionEquivalentWindowPairIdentity(_ identity: String?, for accountKey: String?) {
        self.sessionEquivalentWindowPairIdentities[Self.identityKey(for: accountKey)] = identity
    }

    mutating func invalidateSessionEquivalentWindowPairIdentity(for accountKey: String?) {
        self.sessionEquivalentWindowPairIdentities[Self.identityKey(for: accountKey)] = Self.invalidatedIdentity
    }

    mutating func moveSessionEquivalentWindowPairIdentity(
        from sourceAccountKey: String?,
        to targetAccountKey: String?)
    {
        let sourceKey = Self.identityKey(for: sourceAccountKey)
        let targetKey = Self.identityKey(for: targetAccountKey)
        guard sourceKey != targetKey,
              let sourceIdentity = self.sessionEquivalentWindowPairIdentities[sourceKey]
        else {
            return
        }

        if let targetIdentity = self.sessionEquivalentWindowPairIdentities[targetKey],
           targetIdentity != sourceIdentity
        {
            self.invalidateSessionEquivalentWindowPairIdentity(for: targetAccountKey)
        } else {
            self.sessionEquivalentWindowPairIdentities[targetKey] = sourceIdentity
        }
        self.sessionEquivalentWindowPairIdentities.removeValue(forKey: sourceKey)
    }

    var isEmpty: Bool {
        self.unscoped.isEmpty && self.accounts.values.allSatisfy(\.isEmpty)
    }

    private static func identityKey(for accountKey: String?) -> String {
        guard let accountKey, !accountKey.isEmpty else { return self.unscopedIdentityKey }
        return accountKey
    }
}

private struct ProviderHistoryDocument: Codable, Sendable {
    let version: Int
    let preferredAccountKey: String?
    let unscoped: [PlanUtilizationSeriesHistory]
    let accounts: [String: [PlanUtilizationSeriesHistory]]
    let sessionEquivalentWindowPairIdentities: [String: String]
}

struct PlanUtilizationHistoryStore: Sendable {
    fileprivate static let providerSchemaVersion = 1

    let directoryURL: URL?

    init(directoryURL: URL? = Self.defaultDirectoryURL()) {
        self.directoryURL = directoryURL
    }

    static func defaultAppSupport() -> Self {
        Self()
    }

    typealias FileRevision = SHA256.Digest

    struct LoadedHistory: Sendable {
        var providers: [ProviderInstanceID: PlanUtilizationHistoryBuckets] = [:]
        var revisions: [ProviderInstanceID: FileRevision] = [:]
    }

    /// Explicit full replacement also clears omitted built-ins. Runtime updates use saveProvider.
    func save(_ providers: [ProviderInstanceID: PlanUtilizationHistoryBuckets]) {
        let instanceIDs = Set(UsageProvider.allCases.map(\.instanceID)).union(providers.keys)
        for instanceID in instanceIDs.sorted(by: { $0.rawValue < $1.rawValue }) {
            _ = try? self.write(
                providers[instanceID] ?? PlanUtilizationHistoryBuckets(),
                for: instanceID,
                mode: .replace)
        }
    }

    /// A missing revision only permits creating a new file. Never replace a document we couldn't
    /// decode at startup, or one restored since the last successful load or save.
    func saveProvider(
        _ buckets: PlanUtilizationHistoryBuckets,
        for instanceID: ProviderInstanceID,
        replacing revision: FileRevision?) throws -> FileRevision?
    {
        try self.write(buckets, for: instanceID, mode: .ifUnchanged(revision))
    }

    private enum WriteMode {
        case replace
        case ifUnchanged(FileRevision?)
    }

    private func write(
        _ buckets: PlanUtilizationHistoryBuckets,
        for instanceID: ProviderInstanceID,
        mode: WriteMode) throws -> FileRevision?
    {
        guard let directoryURL = self.directoryURL else { return nil }
        let url = directoryURL.appendingPathComponent("\(instanceID.rawValue).json")
        let data = try Self.encodeProvider(buckets)
        let existing: Data?
        do {
            existing = try Data(contentsOf: url)
        } catch CocoaError.fileReadNoSuchFile {
            existing = nil
        }
        if case let .ifUnchanged(expected) = mode, existing.map({ SHA256.hash(data: $0) }) != expected {
            throw CocoaError(.fileWriteFileExists)
        }

        if data != existing {
            if let data {
                try FileManager.default.createDirectory(at: directoryURL, withIntermediateDirectories: true)
                try data.write(to: url, options: .atomic)
            } else {
                try FileManager.default.removeItem(at: url)
            }
        }
        return data.map { SHA256.hash(data: $0) }
    }

    private static func encodeProvider(_ buckets: PlanUtilizationHistoryBuckets) throws -> Data? {
        let unscoped = self.sortedHistories(buckets.unscoped)
        let accounts = self.sortedAccounts(buckets.accounts)
        guard !unscoped.isEmpty || !accounts.isEmpty || !buckets.sessionEquivalentWindowPairIdentities.isEmpty
        else { return nil }

        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(ProviderHistoryDocument(
            version: self.providerSchemaVersion,
            preferredAccountKey: buckets.preferredAccountKey,
            unscoped: unscoped,
            accounts: accounts,
            sessionEquivalentWindowPairIdentities: buckets.sessionEquivalentWindowPairIdentities))
    }

    func load() -> [ProviderInstanceID: PlanUtilizationHistoryBuckets] {
        self.loadHistory().providers
    }

    func loadHistory() -> LoadedHistory {
        var output = LoadedHistory()
        guard let directoryURL = self.directoryURL,
              let fileURLs = try? FileManager.default.contentsOfDirectory(
                  at: directoryURL,
                  includingPropertiesForKeys: nil)
        else { return output }

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        for fileURL in fileURLs where fileURL.pathExtension == "json" {
            guard let instanceID = ProviderInstanceID(rawValue: fileURL.deletingPathExtension().lastPathComponent),
                  let data = try? Data(contentsOf: fileURL),
                  let decoded = try? decoder.decode(ProviderHistoryDocument.self, from: data)
            else { continue }

            output.providers[instanceID] = Self.decodeProvider(decoded)
            output.revisions[instanceID] = SHA256.hash(data: data)
        }
        return output
    }

    private static func decodeProvider(_ providerHistory: ProviderHistoryDocument) -> PlanUtilizationHistoryBuckets {
        PlanUtilizationHistoryBuckets(
            preferredAccountKey: providerHistory.preferredAccountKey,
            unscoped: self.sortedHistories(providerHistory.unscoped),
            accounts: self.sortedAccounts(providerHistory.accounts),
            sessionEquivalentWindowPairIdentities: providerHistory.sessionEquivalentWindowPairIdentities)
    }

    private static func sortedAccounts(
        _ accounts: [String: [PlanUtilizationSeriesHistory]]) -> [String: [PlanUtilizationSeriesHistory]]
    {
        accounts.compactMapValues { histories in
            let sorted = Self.sortedHistories(histories)
            return sorted.isEmpty ? nil : sorted
        }
    }

    private static func sortedHistories(_ histories: [PlanUtilizationSeriesHistory]) -> [PlanUtilizationSeriesHistory] {
        histories.filter { $0.hasSupportedCadence && !$0.entries.isEmpty }
            .sorted(by: PlanUtilizationSeriesHistory.precedes)
    }

    private static func defaultDirectoryURL() -> URL? {
        guard let root = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else {
            return nil
        }
        let dir = root.appendingPathComponent("com.steipete.codexbar", isDirectory: true)
        return dir.appendingPathComponent("history", isDirectory: true)
    }
}

extension ProviderHistoryDocument {
    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let version = try container.decode(Int.self, forKey: .version)
        guard version == PlanUtilizationHistoryStore.providerSchemaVersion else {
            throw DecodingError.dataCorruptedError(
                forKey: .version,
                in: container,
                debugDescription: "Unsupported provider history schema version \(version)")
        }
        self.version = version
        self.preferredAccountKey = try container.decodeIfPresent(String.self, forKey: .preferredAccountKey)
        self.unscoped = try container.decode([PlanUtilizationSeriesHistory].self, forKey: .unscoped)
        self.accounts = try container.decode([String: [PlanUtilizationSeriesHistory]].self, forKey: .accounts)
        self.sessionEquivalentWindowPairIdentities = try container.decodeIfPresent(
            [String: String].self,
            forKey: .sessionEquivalentWindowPairIdentities) ?? [:]
    }
}

/// One-shot synchronization primitive used by `UsageStore.init` to defer the
/// utility-priority plan-utilization history load until a test chooses to
/// release it. The default `nil` gate is open and the load proceeds immediately.
///
/// Used to verify that `UsageStore.init` returns before disk I/O completes and
/// that the history is applied exactly once after the gate opens.
final class PlanUtilizationHistoryLoadGate: @unchecked Sendable {
    private let lock = NSLock()
    private var continuations: [CheckedContinuation<Bool, Never>] = []
    private var result: Bool?

    var isOpen: Bool {
        self.lock.withLock { self.result == true }
    }

    var isCancelled: Bool {
        self.lock.withLock { self.result == false }
    }

    func wait() async -> Bool {
        await withCheckedContinuation { continuation in
            let result = self.lock.withLock {
                if self.result == nil { self.continuations.append(continuation) }
                return self.result
            }
            if let result { continuation.resume(returning: result) }
        }
    }

    func open() {
        self.finish(opened: true)
    }

    /// Cancellation is sticky so it cannot race ahead of wait() and lose the wakeup.
    func cancel() {
        self.finish(opened: false)
    }

    private func finish(opened: Bool) {
        let pending = self.lock.withLock { () -> [CheckedContinuation<Bool, Never>] in
            guard self.result == nil else { return [] }
            self.result = opened
            defer { self.continuations.removeAll() }
            return self.continuations
        }
        for continuation in pending {
            continuation.resume(returning: opened)
        }
    }
}
