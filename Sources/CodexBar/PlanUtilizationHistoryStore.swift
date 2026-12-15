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

    var isQuotaObservation: Bool {
        self == .antigravityGemini || self == .antigravityClaudeGPT
    }

    func canonicalWindowMinutes(_ windowMinutes: Int) -> Int {
        switch self {
        case .session where (295...305).contains(windowMinutes):
            300
        case .weekly where (10070...10090).contains(windowMinutes):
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
        self.name = name
        self.windowMinutes = windowMinutes
        let needsSorting = entries.indices.dropFirst().contains {
            PlanUtilizationHistoryEntry.precedes(entries[$0], entries[$0 - 1])
        }
        self.entries = needsSorting ? entries.sorted(by: PlanUtilizationHistoryEntry.precedes) : entries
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
        let key = Self.identityKey(for: accountKey)
        if let identity {
            self.sessionEquivalentWindowPairIdentities[key] = identity
        } else {
            self.sessionEquivalentWindowPairIdentities.removeValue(forKey: key)
        }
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
            self.sessionEquivalentWindowPairIdentities[targetKey] = Self.invalidatedIdentity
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
        Dictionary(
            uniqueKeysWithValues: accounts.compactMap { accountKey, histories in
                let sorted = Self.sortedHistories(histories)
                guard !sorted.isEmpty else { return nil }
                return (accountKey, sorted)
            })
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
    private enum State {
        case closed
        case open
        case cancelled
    }

    private let lock = NSLock()
    private var continuations: [CheckedContinuation<Bool, Never>] = []
    private var state: State = .closed

    init() {}

    var isOpen: Bool {
        self.lock.lock()
        defer { self.lock.unlock() }
        return self.state == .open
    }

    var isCancelled: Bool {
        self.lock.lock()
        defer { self.lock.unlock() }
        return self.state == .cancelled
    }

    func wait() async -> Bool {
        await withCheckedContinuation { continuation in
            self.lock.lock()
            switch self.state {
            case .open:
                self.lock.unlock()
                continuation.resume(returning: true)
            case .cancelled:
                self.lock.unlock()
                continuation.resume(returning: false)
            case .closed:
                self.continuations.append(continuation)
                self.lock.unlock()
            }
        }
    }

    func open() {
        self.lock.lock()
        guard self.state == .closed else {
            self.lock.unlock()
            return
        }
        self.state = .open
        let pending = self.continuations
        self.continuations.removeAll()
        self.lock.unlock()
        for continuation in pending {
            continuation.resume(returning: true)
        }
    }

    /// Cancels this one-shot gate and resumes pending or future waiters with
    /// `false`. Cancellation is sticky so it cannot race ahead of `wait()` and
    /// lose the wakeup that drains the load task.
    func cancel() {
        self.lock.lock()
        guard self.state == .closed else {
            self.lock.unlock()
            return
        }
        self.state = .cancelled
        let pending = self.continuations
        self.continuations.removeAll()
        self.lock.unlock()
        for continuation in pending {
            continuation.resume(returning: false)
        }
    }
}
