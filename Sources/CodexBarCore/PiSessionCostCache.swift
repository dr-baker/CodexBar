#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
import Foundation

enum PiSessionCostCacheIO {
    /// Artifact schema version. Pricing changes are tracked separately by `pricingKey`.
    /// v10 adds per-session project, title and last-reply metadata, which requires one full reparse.
    static let artifactVersion = 10

    /// A scope check still reads the artifact. Its bytes can change without a change in file metadata.
    private struct SavedScope {
        let digest: SHA256.Digest
        let fingerprint: String

        init?(cache: PiSessionCostCache, digest: @autoclosure () -> SHA256.Digest) {
            // The fingerprint contains actual paths. Oversized scopes use the normal decoder.
            guard cache.version == PiSessionCostCacheIO.artifactVersion,
                  let fingerprint = cache.sessionRootsFingerprint,
                  fingerprint.utf8.count <= 64 * 1024
            else { return nil }
            self.fingerprint = fingerprint
            self.digest = digest()
        }
    }

    private static let savedScope = CostUsageScanExecutor.LockedState<SavedScope?>(nil)

    private static func defaultCacheRoot() -> URL {
        let root = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first!
        return root.appendingPathComponent("CodexBar", isDirectory: true)
    }

    static func cacheFileURL(cacheRoot: URL? = nil) -> URL {
        let root = cacheRoot ?? self.defaultCacheRoot()
        return root
            .appendingPathComponent("cost-usage", isDirectory: true)
            .appendingPathComponent("pi-sessions-v\(Self.artifactVersion).json", isDirectory: false)
    }

    static func load(cacheRoot: URL? = nil) -> PiSessionCostCache {
        let url = self.cacheFileURL(cacheRoot: cacheRoot)
        return self.decode(try? Data(contentsOf: url))
    }

    static func loadSessionRootsFingerprint(cacheRoot: URL?) -> String? {
        let url = self.cacheFileURL(cacheRoot: cacheRoot)
        let data = try? Data(contentsOf: url)
        let digest = data.map { SHA256.hash(data: $0) }
        if let digest, let saved = self.savedScope.withLock({ $0 }), saved.digest == digest {
            return saved.fingerprint
        }
        // After a restart or an external write, validate the entire ledger once before reuse.
        let cache = self.decode(data)
        if let digest {
            let scope = SavedScope(cache: cache, digest: digest)
            self.savedScope.withLock { $0 = scope }
        }
        return cache.sessionRootsFingerprint
    }

    private static func decode(_ data: Data?) -> PiSessionCostCache {
        guard let data,
              let decoded = try? JSONDecoder().decode(PiSessionCostCache.self, from: data),
              decoded.version == Self.artifactVersion
        else {
            self.savedScope.withLock { $0 = nil }
            return PiSessionCostCache()
        }
        self.savedScope.withLock { saved in
            if let previous = saved,
               decoded.sessionRootsFingerprint?.utf8.elementsEqual(previous.fingerprint.utf8) != true
            {
                saved = nil
            }
        }
        return decoded
    }

    static func save(
        cache: PiSessionCostCache,
        cacheRoot: URL? = nil,
        calendar: Calendar = .current)
    {
        let url = self.cacheFileURL(cacheRoot: cacheRoot)
        let dir = url.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        var cache = cache
        cache.timeZoneIdentifier = calendar.timeZone.identifier
        // Write at the final path: FileManager replacement can lose the destination on Linux.
        guard let data = try? JSONEncoder().encode(cache),
              (try? data.write(to: url, options: [.atomic])) != nil
        else {
            self.savedScope.withLock { $0 = nil }
            return
        }
        let scope = SavedScope(cache: cache, digest: SHA256.hash(data: data))
        self.savedScope.withLock { $0 = scope }
    }
}

struct PiSessionCostCache: Codable {
    var version: Int
    var lastScanUnixMs: Int64 = 0
    var scanSinceKey: String?
    var scanUntilKey: String?
    var timeZoneIdentifier: String?
    var pricingKey: String?
    var sessionRootsFingerprint: String?
    var daysByProvider: [String: [String: [String: PiPackedUsage]]] = [:]
    /// Deduped usage per session key; written only by the rebuild that writes `daysByProvider`.
    var sessions: [String: PiSessionUsage] = [:]
    var files: [String: PiSessionFileUsage] = [:]

    init(version: Int = PiSessionCostCacheIO.artifactVersion) {
        self.version = version
    }
}

struct PiSessionUsage: Codable, Equatable {
    var projectPath: String?
    /// Pi `--…--` project folder name, kept only when the header has no usable `cwd`.
    var projectSlug: String?
    var title: String?
    var lastActivityUnixMs: Int64
    var contributions: [String: [String: [String: PiPackedUsage]]]
}

struct PiSessionFileUsage: Codable {
    var mtimeUnixMs: Int64
    var size: Int64
    var parsedBytes: Int64
    var fileIdentity: String?
    var sessionID: String?
    var projectPath: String?
    var title: String?
    var lastModelContext: PiModelContext?
    /// Newest assistant reply in the scan window; nil in early v10 artifacts or when no reply has a timestamp.
    var lastAssistantUnixMs: Int64?
    var contributions: [String: [String: [String: PiPackedUsage]]]
    var unkeyedContributions: [String: [String: [String: PiPackedUsage]]]
    var entryUsages: [String: PiSessionEntryUsage]
    var unsupportedAssistantDayKeys: Set<String>
    var hasUndatedUnsupportedAssistant: Bool

    init(
        mtimeUnixMs: Int64,
        size: Int64,
        parsedBytes: Int64,
        fileIdentity: String? = nil,
        sessionID: String? = nil,
        projectPath: String? = nil,
        title: String? = nil,
        lastModelContext: PiModelContext?,
        lastAssistantUnixMs: Int64? = nil,
        contributions: [String: [String: [String: PiPackedUsage]]],
        unkeyedContributions: [String: [String: [String: PiPackedUsage]]] = [:],
        entryUsages: [String: PiSessionEntryUsage] = [:],
        unsupportedAssistantDayKeys: Set<String> = [],
        hasUndatedUnsupportedAssistant: Bool = false)
    {
        self.mtimeUnixMs = mtimeUnixMs
        self.size = size
        self.parsedBytes = parsedBytes
        self.fileIdentity = fileIdentity
        self.sessionID = sessionID
        self.projectPath = projectPath
        self.title = title
        self.lastModelContext = lastModelContext
        self.lastAssistantUnixMs = lastAssistantUnixMs
        self.contributions = contributions
        self.unkeyedContributions = unkeyedContributions
        self.entryUsages = entryUsages
        self.unsupportedAssistantDayKeys = unsupportedAssistantDayKeys
        self.hasUndatedUnsupportedAssistant = hasUndatedUnsupportedAssistant
    }

    var requiresFullReparseOnChange: Bool {
        self.hasUndatedUnsupportedAssistant || !self.unsupportedAssistantDayKeys.isEmpty ||
            self.contributions.values.contains { days in
                days.values.contains { models in
                    models.values.contains { ($0.usageSampleCount ?? 0) > $0.costSampleCount }
                }
            }
    }
}

struct PiSessionEntryUsage: Codable, Equatable {
    var providerRawValue: String
    var dayKey: String
    var modelName: String
    var usage: PiPackedUsage
}

struct PiModelContext: Codable, Equatable {
    var providerRawValue: String
    var modelName: String
    var isUnsupportedBackend: Bool = false
}

struct PiPackedUsage: Codable, Equatable {
    var inputTokens: Int = 0
    var cacheReadTokens: Int = 0
    var cacheWriteTokens: Int = 0
    var outputTokens: Int = 0
    var totalTokens: Int = 0
    var costNanos: Int64 = 0
    var costSampleCount: Int = 0
    var usageSampleCount: Int?

    var isZero: Bool {
        self.inputTokens == 0
            && self.cacheReadTokens == 0
            && self.cacheWriteTokens == 0
            && self.outputTokens == 0
            && self.totalTokens == 0
            && self.costNanos == 0
            && self.costSampleCount == 0
            && (self.usageSampleCount ?? 0) == 0
    }
}
